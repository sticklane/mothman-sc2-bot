#lang racket/base

;; =============================================================================
;; `tools/audit-human-fairplay.rkt` - Automated Human Fair-Play Physics Gate
;;
;; Pure-Racket, zero-Python static + `.SC2Replay` MPQ physics auditor enforcing
;; all 8 hard invariants from Spec 03 (`03-human-fairplay-apm-spm.md`):
;;   FP-1: STATIC_BANNED_EXPLOITS (banned harvest/drill/bypass symbols + dashes)
;;   FP-2: MINERAL_DECEL_SKIPS (bot per-worker Move/Hold -> Gather/Return <= 28f = 0; pro rhythmic cycles = 0)
;;   FP-3: OPENING_SPLIT_AND_BOUNCE_LOCK (loop-0 split = 0; <=5s splits <= 6; bot <=336f bounce lock = 0)
;;   FP-4: MINERAL_DRILL_STACKS (enemy-TH 3666 phase or >=3w 3666->23 <=16f = 0)
;;   FP-5: HUMAN_APM_AND_BURST (pro p90+: mean <= 480, rolling 60s <= 700, 5s burst <= 1450)
;;   FP-6: HUMAN_EPM_AND_SPAM_RATIO (pro p95+: mean <= 300, 60s <= 340, EPM/APM >= 0.35, dup <= 28%)
;;   FP-7: HUMAN_SPM_AND_FIXATION_DWELL (mean <= 48, 60s <= 80, bot dwell >= 8f, bot fix >= 4f)
;;   FP-8: VIEWPORT_LOCALITY_AND_BATCHING (bot 0 offscreen viewport cmds, batch >= 4.0, 1u <= 20%)
;; =============================================================================

(require json
         racket/cmdline
         racket/file
         racket/format
         racket/list
         racket/match
         racket/math
         racket/path
         racket/runtime-path
         racket/set
         racket/string
         "../lib/sc2-mpq-replay-parser.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt")

(provide (struct-out fairplay-trace-ev)
         BANNED-EXPLOIT-IDENTIFIERS
         GLOBAL-MACRO-NONE-ABILITY-IDS
         audit-static-fairplay
         parse-fairplay-game-events
         controller-step-results->trace-events
         audit-event-trace-fairplay
         audit-replay-fairplay
         audit-replay-path-or-dir)

(define-runtime-path REPO-ROOT "..")

;; Normalized replay / wire trace event:
;;   kind:
;;     'cmd        : data = (list abil-kind target-kind tx ty target-tag unit-tags raw-abil-id)
;;                   abil-kind in '(worker-gather worker-return move hold attack
;;                                  viewport-action global-macro rally-workers other)
;;     'sel-delta  : data = (list cg-id new-sel-tags)
;;     'cg-update  : data = (list cg-idx upd-op active-tags)
;;     'cam-update : data = (list cam-x cam-y)
(struct fairplay-trace-ev (gl uid kind data) #:transparent)

(define BANNED-EXPLOIT-IDENTIFIERS
  '("frame0-pro-worker-split-commands"
    "SC2-WORKER-PATCH-ASSIGNMENT"
    "worker-drill-stack-attack"
    "select-worker-drill-stack-mineral-patch"
    "counter-enemy-worker-drill"
    "push-probe-with-building"
    "PRESERVED-ECON-HEAD-SET"
    "PRESERVED-TACTIC-HEAD-SET"
    "PRESERVED-TACTIC-CAST-SET"))

(define (round2 x)
  (/ (round (* 100.0 (exact->inexact x))) 100.0))

(define (bytes->utf8 b)
  (cond
    [(bytes? b) (bytes->string/utf-8 b #\?)]
    [(string? b) b]
    [else (format "~a" b)]))

;; =============================================================================
;; 1. FP-1: Static Source & Layering Gate
;; =============================================================================

(define (collect-code-files roots)
  (for*/list ([r (in-list roots)]
              #:when (or (file-exists? r) (directory-exists? r))
              [p (in-list (if (file-exists? r)
                              (list ( simplify-path r))
                              (find-files
                               (lambda (f)
                                 (define s (path->string f))
                                 (and (not (string-contains? s "/compiled/"))
                                      (not (string-contains? s "/target/"))
                                      (or (string-suffix? s ".rkt")
                                          (string-suffix? s ".py"))))
                               r)))])
    p))

(define (strip-racket-line-comment ln)
  (let loop ([i 0] [in-str? #f] [esc? #f])
    (cond
      [(>= i (string-length ln)) ln]
      [esc? (loop (add1 i) in-str? #f)]
      [(char=? (string-ref ln i) #\\) (loop (add1 i) in-str? #t)]
      [(char=? (string-ref ln i) #\") (loop (add1 i) (not in-str?) #f)]
      [(and (not in-str?) (char=? (string-ref ln i) #\;))
       (substring ln 0 i)]
      [else (loop (add1 i) in-str? #f)])))

(define (v2-dash-checked-path? fstr)
  (or (string-contains? fstr "/builds/")
      (string-contains? fstr "/lib/sc2-tech-graph.rkt")
      (string-contains? fstr "/lib/macro/")
      (string-contains? fstr "/lib/fairplay/")
      (string-contains? fstr "/lib/tactics/tactics-types.rkt")
      (string-contains? fstr "/lib/tactics/combat-sim.rkt")
      (string-contains? fstr "/lib/tactics/squad-registry.rkt")
      (string-contains? fstr "/lib/tactics/squad-abilities.rkt")
      (string-contains? fstr "/lib/tactics/squad-micro.rkt")
      (string-contains? fstr "/lib/tactics/tactics-engine.rkt")
      (string-contains? fstr "/lib/tactics/concave-positioning.rkt")
      (string-contains? fstr "/bots/")
      (string-contains? fstr "/sim/")
      (string-contains? fstr "/tests/fairplay-controller-test.rkt")
      (string-contains? fstr "/tools/audit-human-fairplay.rkt")))

(define (audit-static-fairplay [roots #f] #:v2-only? [v2-only? #f])
  (define eff-roots
    (cond
      [roots (if (list? roots) roots (list roots))]
      [v2-only?
       (list (build-path REPO-ROOT "builds")
             (build-path REPO-ROOT "lib" "sc2-tech-graph.rkt")
             (build-path REPO-ROOT "lib" "macro")
             (build-path REPO-ROOT "lib" "fairplay")
             (build-path REPO-ROOT "tests" "fairplay-controller-test.rkt")
             (build-path REPO-ROOT "tools" "audit-human-fairplay.rkt"))]
      [else
       (list (build-path REPO-ROOT "builds")
             (build-path REPO-ROOT "lib")
             (build-path REPO-ROOT "bots")
             (build-path REPO-ROOT "sim"))]))
  (define files (collect-code-files eff-roots))
  (define self-path (simplify-path (build-path REPO-ROOT "tools" "audit-human-fairplay.rkt")))
  (define banned-hits '())
  (define layering-hits '())
  (define em-dash-hits 0)
  (define en-dash-hits 0)

  (for ([f (in-list files)])
    (define sf (simplify-path f))
    (define fstr (path->string sf))
    (define txt (file->string sf))
    (when (or roots v2-only? (v2-dash-checked-path? fstr))
      (set! em-dash-hits (+ em-dash-hits (for/sum ([ch (in-string txt)] #:when (char=? ch #\u2014)) 1)))
      (set! en-dash-hits (+ en-dash-hits (for/sum ([ch (in-string txt)] #:when (char=? ch #\u2013)) 1))))
    (unless (equal? sf self-path)
      (define in-fairplay? (string-contains? fstr "/lib/fairplay/"))
      (for ([ln (in-list (string-split txt "\n"))]
            [lno (in-naturals 1)])
        (define code-only (strip-racket-line-comment ln))
        (for ([tok (in-list BANNED-EXPLOIT-IDENTIFIERS)])
          (when (string-contains? code-only tok)
            (set! banned-hits
                  (cons (hasheq 'file fstr 'line lno 'token tok) banned-hits))))
        (when (and in-fairplay?
                   (or (string-contains? code-only "bot-runtime.rkt")
                       (string-contains? code-only "sc2-protobuf-ws.rkt")))
          (set! layering-hits
                (cons (hasheq 'file fstr 'line lno 'violation "forbidden-upward-import")
                      layering-hits))))))

  (define pass?
    (and (null? banned-hits)
         (null? layering-hits)
         (= em-dash-hits 0)
         (= en-dash-hits 0)))
  (hasheq 'pass pass?
          'files_scanned (length files)
          'banned_exploit_hits (length banned-hits)
          'banned_samples (take (reverse banned-hits) (min 10 (length banned-hits)))
          'fairplay_layering_hits (length layering-hits)
          'em_dash_hits em-dash-hits
          'en_dash_hits en-dash-hits))

;; =============================================================================
;; 2. Bit-Packed Blizzard `replay.game.events` Decoder (with Camera Event 49!)
;; =============================================================================

(struct bit-reader (buf len [byte-idx #:mutable] [bit-idx #:mutable]) #:transparent)

(define (br-eof? br)
  (>= (bit-reader-byte-idx br) (bit-reader-len br)))

(define (br-align! br)
  (when (> (bit-reader-bit-idx br) 0)
    (set-bit-reader-byte-idx! br (add1 (bit-reader-byte-idx br)))
    (set-bit-reader-bit-idx! br 0)))

(define (br-read-bits! br total-bits)
  (let loop ([rem total-bits] [acc 0])
    (if (<= rem 0)
        acc
        (let ([b-idx (bit-reader-byte-idx br)]
              [bit-off (bit-reader-bit-idx br)])
          (when (>= b-idx (bit-reader-len br))
            (error 'br-read-bits! "EOF at byte ~a" b-idx))
          (define avail (- 8 bit-off))
          (define chunk (min rem avail))
          (define byte-val (bytes-ref (bit-reader-buf br) b-idx))
          (define mask (sub1 (arithmetic-shift 1 chunk)))
          (define bits (bitwise-and (arithmetic-shift byte-val (- bit-off)) mask))
          (define next-bit (+ bit-off chunk))
          (if (= next-bit 8)
              (begin
                (set-bit-reader-byte-idx! br (add1 b-idx))
                (set-bit-reader-bit-idx! br 0))
              (set-bit-reader-bit-idx! br next-bit))
          (loop (- rem chunk) (bitwise-ior (arithmetic-shift acc chunk) bits))))))

(define (br-read-bool! br) (= (br-read-bits! br 1) 1))
(define (br-skip-bits! br n) (void (br-read-bits! br n)))

(define (br-skip-string! br len-bits)
  (define n (br-read-bits! br len-bits))
  (br-align! br)
  (define next (+ (bit-reader-byte-idx br) n))
  (when (> next (bit-reader-len br))
    (error 'br-skip-string! "EOF skipping string"))
  (set-bit-reader-byte-idx! br next))

(define (br-skip-blob! br n-bytes)
  (br-align! br)
  (define next (+ (bit-reader-byte-idx br) n-bytes))
  (when (> next (bit-reader-len br))
    (error 'br-skip-blob! "EOF skipping blob"))
  (set-bit-reader-byte-idx! br next))

(define (br-read-svaruint32! br)
  (case (br-read-bits! br 2)
    [(0) (br-read-bits! br 6)]
    [(1) (br-read-bits! br 14)]
    [(2) (br-read-bits! br 22)]
    [(3) (br-read-bits! br 32)]))

(define (read-selection-mask! br)
  (case (br-read-bits! br 2)
    [(0) '(none)]
    [(1)
     (define n (br-read-bits! br 9))
     (list 'mask n (br-read-bits! br n))]
    [(2)
     (define n (br-read-bits! br 9))
     (list 'one (for/list ([_ (in-range n)]) (br-read-bits! br 9)))]
    [(3)
     (define n (br-read-bits! br 9))
     (list 'zero (for/list ([_ (in-range n)]) (br-read-bits! br 9)))]))

(define (apply-remove-mask current mask-spec)
  (case (car mask-spec)
    [(none) current]
    [(mask)
     (define mask-int (caddr mask-spec))
     (for/list ([u (in-list current)]
                [idx (in-naturals)]
                #:when (not (bitwise-bit-set? mask-int idx)))
       u)]
    [(one)
     (define drop-idxs (cadr mask-spec))
     (for/list ([u (in-list current)]
                [idx (in-naturals)]
                #:when (not (member idx drop-idxs)))
       u)]
    [(zero)
     (define keep-idxs (cadr mask-spec))
     (define vec (list->vector current))
     (define vlen (vector-length vec))
     (for/list ([idx (in-list keep-idxs)] #:when (< idx vlen))
       (vector-ref vec idx))]))

(define (merge-selection kept added)
  (remove-duplicates (sort (append kept added) <) =))

(define (norm-abil-link base-build raw-al)
  (cond
    [(not raw-al) #f]
    [(and (>= base-build 80949) (<= base-build 92440) (>= raw-al 699)) (add1 raw-al)]
    [else raw-al]))

(define (classify-replay-abil base-build raw-al ac target-kind tgt-type sel-types)
  (define al (norm-abil-link base-build raw-al))
  (define has-worker?
    (and (pair? sel-types)
         (ormap (lambda (s) (member s '("Drone" "SCV" "Probe"))) sel-types)))
  (cond
    ;; Smart right-click gather on neutral mineral or gas building
    [(and (not al) (eq? target-kind 'unit) tgt-type
          (or (string-contains? tgt-type "Mineral")
              (member tgt-type '("Assimilator" "AssimilatorRich" "Refinery" "RefineryRich" "Extractor" "ExtractorRich")))
          has-worker?)
     'worker-gather]
    ;; Smart right-click return cargo on TownHall
    [(and (not al) (eq? target-kind 'unit) tgt-type
          (member tgt-type '("Hatchery" "Lair" "Hive" "CommandCenter" "OrbitalCommand" "PlanetaryFortress" "Nexus"))
          has-worker?)
     'worker-return]
    ;; Smart right-click move on point
    [(and (not al) (eq? target-kind 'point)) 'move]
    ;; Smart right-click attack on enemy unit
    [(and (not al) (eq? target-kind 'unit)) 'attack]
    [(not al) 'other]
    ;; Explicit Harvest Gather / Return (SCV 119/121, Probe 120/122, Drone 184/186)
    [(memv al '(119 120 121 122 184 186))
     (cond
       [(= ac 0) 'worker-gather]
       [(= ac 1) 'worker-return]
       [else 'other])]
    ;; Move / Patrol / HoldPosition (42, 43)
    [(memv al '(42 43))
     (cond
       [(= ac 2) 'hold]
       [else 'move])]
    ;; Attack (45, 46)
    [(memv al '(45 46)) 'attack]
    ;; TownHall RallyWorkers on TargetPoint (minimap-coarse CG 4 rally: CC 104/0, Nexus 105/0, Hatch 106/1)
    [(and (eq? target-kind 'point)
          (or (and (= al 104) (= ac 0))
              (and (= al 105) (= ac 0))
              (and (= al 106) (= ac 1))))
     'rally-workers]
    ;; Unit-targeted commands & explicit builds/spells on viewport
    [(eq? target-kind 'unit) 'viewport-action]
    [(eq? target-kind 'point) 'viewport-action]
    [else 'global-macro]))

(define (parse-game-events-stream raw-bytes cmd-flags-bits has-unit-group? base-build utag->type
                                  [utag->cocoon-spans #f])
  (define br (bit-reader raw-bytes (bytes-length raw-bytes) 0 0))
  (define user-cgs (make-hasheqv))
  (define user-last-cmd (make-hasheqv))
  (define (get-cgs uid)
    (hash-ref! user-cgs uid (lambda () (make-vector 11 '()))))
  (define (tag-is-cocoon-or-egg-at? t gl*)
    (or (let ([tn (and (hash? utag->type) (hash-ref utag->type t #f))])
          (and (string? tn)
               (or (string-contains? tn "Cocoon")
                   (string-contains? tn "Egg"))))
        (and (hash? utag->cocoon-spans)
             (ormap (lambda (sp)
                      (and (>= gl* (- (car sp) 4))
                           (<= gl* (cdr sp))))
                    (hash-ref utag->cocoon-spans t '())))))
  (let loop ([gl 0] [evs '()])
    (if (br-eof? br)
        (reverse evs)
        (let* ([delta (br-read-svaruint32! br)]
               [uid (br-read-bits! br 5)]
               [ev-id (br-read-bits! br 7)]
               [gl* (+ gl delta)])
          (define maybe-ev
            (case ev-id
              [(0)
               (br-skip-bits! br 4)
               (case (br-read-bits! br 5)
                 [(0 6) (br-skip-bits! br 8)]
                 [(1 14 18) (when (br-read-bool! br) (br-skip-bits! br 4))]
                 [(2) (br-skip-bits! br 4)]
                 [(3) (when (br-read-bool! br) (br-skip-bits! br 5))]
                 [(4) (when (br-read-bool! br) (br-skip-bits! br 8))]
                 [(5) (br-skip-bits! br 6)]
                 [(7 9 16 19 20 22 23 24) (br-skip-bits! br 32)]
                 [(8) (br-skip-bits! br 2)]
                 [(10 11 12 15) (br-skip-string! br 9)]
                 [(13) (br-skip-bits! br (* (br-read-bits! br 16) 32))]
                 [(17) (br-skip-bits! br 1)]
                 [(21) (br-skip-bits! br (* (br-read-bits! br 3) 32))]
                 [else (error 'parse-game-events "Bad lobby slot tag")])
               #f]
              [(1 15 16 19 35 114) (br-skip-bits! br 8) #f]
              [(2 3 4 5 8 17 22 23 44 50 52 54 63 68 69 73 74 77 78 80 81 86 87 96 111) #f]
              [(6 25 39 46 48 51 64 65 71 72 75 79 83 84 85 88 89 90 91 93 94 98 110 116 117 118 119)
               (br-skip-bits! br 32) #f]
              [(7) (br-skip-bits! br 106) (br-skip-string! br 9) #f]
              [(9 67) (br-skip-string! br 7) #f]
              [(10) (br-skip-string! br 6) #f]
              [(11) (br-skip-string! br 6) (br-skip-bits! br 32) (br-skip-string! br 7) #f]
              [(12) (br-skip-bits! br 32) (br-skip-string! br 6) (br-skip-string! br 12) #f]
              [(13) (br-skip-bits! br (* (br-read-bits! br 5) 8)) (br-skip-string! br 7) #f]
              [(14) (br-skip-bits! br 35) #f]
              [(18 34) (br-skip-bits! br 3) #f]
              [(20 115) (when (br-read-bool! br) (br-skip-bits! br 32)) #f]
              [(21) (br-skip-string! br 11) (br-skip-bits! br 2) (br-skip-string! br 8) (br-skip-string! br 10) #f]
              [(24 26) (br-skip-bits! br 96) (br-skip-string! br 10) (br-skip-string! br 10) #f]
              [(27) ; ECmd
               (define _cmd-flags (br-read-bits! br cmd-flags-bits))
               (define has-abil? (br-read-bool! br))
               (define abil-link (and has-abil? (br-read-bits! br 16)))
               (define abil-cmd-idx (or (and has-abil? (br-read-bits! br 5)) 0))
               (define _abil-cmd-data (and has-abil? (and (br-read-bool! br) (br-read-bits! br 8))))
               (define-values (tk tx ty ttag)
                 (case (br-read-bits! br 2)
                   [(0) (values 'none 0.0 0.0 0)]
                   [(1)
                    (define rx (br-read-bits! br 20))
                    (define ry (br-read-bits! br 20))
                    (br-skip-bits! br 32)
                    (values 'point (/ rx 4096.0) (/ ry 4096.0) 0)]
                   [(2)
                    (br-skip-bits! br 24)
                    (define ut (br-read-bits! br 32))
                    (br-skip-bits! br 16)
                    (when (br-read-bool! br) (br-skip-bits! br 4))
                    (when (br-read-bool! br) (br-skip-bits! br 4))
                    (define rx (br-read-bits! br 20))
                    (define ry (br-read-bits! br 20))
                    (br-skip-bits! br 32)
                    (values 'unit (/ rx 4096.0) (/ ry 4096.0) ut)]
                   [(3)
                    (br-skip-bits! br 32)
                    (values 'none 0.0 0.0 0)]))
               (br-skip-bits! br 32)
               (when (br-read-bool! br) (br-skip-bits! br 32))
               (when (and has-unit-group? (br-read-bool! br)) (br-skip-bits! br 32))
               (define active-sel (vector-ref (get-cgs uid) 10))
               (define sel-types
                 (if (hash? utag->type)
                     (filter values (map (lambda (u) (hash-ref utag->type u #f)) active-sel))
                     '()))
               (define tgt-type
                 (and (hash? utag->type) (> ttag 0) (hash-ref utag->type ttag #f)))
               (define ab-kind
                 (classify-replay-abil base-build abil-link abil-cmd-idx tk tgt-type sel-types))
               (define raw-id (+ (* (or abil-link 0) 32) abil-cmd-idx))
               (hash-set! user-last-cmd uid (vector ab-kind raw-id abil-link abil-cmd-idx))
               (fairplay-trace-ev gl* uid 'cmd (list ab-kind tk tx ty ttag active-sel raw-id))]
              [(28) ; ESelectionDelta
               (define cg-id (br-read-bits! br 4))
               (br-skip-bits! br 9)
               (define mask-spec (read-selection-mask! br))
               (br-skip-bits! br (* (br-read-bits! br 9) 41))
               (define n-tags (br-read-bits! br 9))
               (define add-tags (for/list ([_ (in-range n-tags)]) (br-read-bits! br 32)))
               (define-values (new-sel passive-cand?)
                 (cond
                   [(<= cg-id 10)
                    (define cgs (get-cgs uid))
                    (define prev-sel (vector-ref cgs cg-id))
                    (define ns (merge-selection (apply-remove-mask prev-sel mask-spec) add-tags))
                    (vector-set! cgs cg-id ns)
                    (define death-shrink?
                      (and (= cg-id 10)
                           (null? add-tags)
                           (pair? ns)
                           (< (length ns) (length prev-sel))
                           (for/and ([t (in-list ns)]) (memv t prev-sel))))
                    (define cocoon-morph?
                      (and (= cg-id 10)
                           (pair? add-tags)
                           (ormap (lambda (t) (tag-is-cocoon-or-egg-at? t gl*)) add-tags)
                           (for/and ([t (in-list add-tags)])
                             (or (memv t prev-sel)
                                 (tag-is-cocoon-or-egg-at? t gl*)))))
                    (values ns (or death-shrink? cocoon-morph?))]
                   [else (values '() #f)]))
               (fairplay-trace-ev gl* uid 'sel-delta (list cg-id new-sel passive-cand?))]
              [(29) ; EControlGroupUpdate
               (define cg-idx (br-read-bits! br 4))
               (define upd-op (br-read-bits! br 3))
               (define mask-spec (read-selection-mask! br))
               (when (< cg-idx 10)
                 (define cgs (get-cgs uid))
                 (define active (vector-ref cgs 10))
                 (case upd-op
                   [(0) (vector-set! cgs cg-idx active)]
                   [(1) (vector-set! cgs cg-idx (merge-selection (apply-remove-mask (vector-ref cgs cg-idx) mask-spec) active))]
                   [(2)
                    (define g (apply-remove-mask (vector-ref cgs cg-idx) mask-spec))
                    (vector-set! cgs cg-idx g)
                    (vector-set! cgs 10 g)]
                   [(3) (vector-set! cgs cg-idx '())]
                   [(4)
                    (for ([i (in-range 10)])
                      (vector-set! cgs i (filter (lambda (x) (not (member x active))) (vector-ref cgs i))))
                    (vector-set! cgs cg-idx active)]
                   [(5)
                    (for ([i (in-range 10)])
                      (vector-set! cgs i (filter (lambda (x) (not (member x active))) (vector-ref cgs i))))
                    (vector-set! cgs cg-idx (merge-selection (apply-remove-mask (vector-ref cgs cg-idx) mask-spec) active))]))
               (fairplay-trace-ev gl* uid 'cg-update (list cg-idx upd-op (vector-ref (get-cgs uid) 10)))]
              [(30) (br-skip-bits! br 123) #f]
              [(31) (br-skip-bits! br 4) (br-skip-bits! br (* (br-read-bits! br 3) 32)) #f]
              [(32) (br-skip-string! br 10) #f]
              [(33) (br-skip-bits! br 192) #f]
              [(36)
               (br-skip-bits! br 112)
               (when (br-read-bool! br) (br-skip-bits! br 4))
               (when (br-read-bool! br) (br-skip-bits! br 4))
               (br-skip-bits! br 106)
               #f]
              [(37) (br-skip-string! br 10) (br-skip-string! br 10) #f]
              [(38 41 45 47 53 82 107) (br-skip-bits! br 64) #f]
              [(40) (br-skip-bits! br 40) #f]
              [(42) (br-skip-bits! br (+ (* (br-read-bits! br 5) 9) 1)) #f]
              [(43)
               (for ([_ (in-range (br-read-bits! br 5))])
                 (br-skip-bits! br 6)
                 (br-skip-string! br 8)
                 (when (br-read-bool! br) (br-skip-string! br 7))
                 (when (br-read-bool! br) (br-skip-string! br 8))
                 (when (br-read-bool! br) (br-skip-blob! br 40)))
               (br-skip-bits! br 1)
               #f]
              [(49) ; ECameraUpdate
               (define cam-xy
                 (if (br-read-bool! br)
                     (let ([cx (/ (br-read-bits! br 16) 256.0)]
                           [cy (/ (br-read-bits! br 16) 256.0)])
                       (list cx cy))
                     #f))
               (when (br-read-bool! br) (br-skip-bits! br 16))
               (when (br-read-bool! br) (br-skip-bits! br 16))
               (when (br-read-bool! br) (br-skip-bits! br 16))
               (when (br-read-bool! br) (br-skip-bits! br 8))
               (br-skip-bits! br 1)
               (and cam-xy (fairplay-trace-ev gl* uid 'cam-update cam-xy))]
              [(55)
               (br-skip-bits! br 64)
               (case (br-read-bits! br 3)
                 [(0) (void)]
                 [(1) (br-skip-bits! br 1)]
                 [(2 3 5) (br-skip-bits! br 32)]
                 [(4) (br-skip-string! br 11)]
                 [else (error 'parse-game-events "Bad dialog")])
               #f]
              [(56)
               (br-skip-bits! br (* (br-read-bits! br 7) 32))
               (br-skip-bits! br (* (br-read-bits! br 7) 32))
               #f]
              [(57 112) (br-skip-bits! br 1) #f]
              [(58) (br-skip-bits! br 135) #f]
              [(59) (br-skip-bits! br 102) #f]
              [(60 66 95 108) (br-skip-bits! br 16) #f]
              [(61) (br-skip-bits! br 33) #f]
              [(62) (br-skip-bits! br 29) #f]
              [(70) (br-skip-bits! br (* (br-read-bits! br 3) 32)) #f]
              [(76)
               (br-skip-bits! br 32)
               (when (br-read-bool! br)
                 (br-skip-bits! br 21)
                 (when (br-read-bool! br) (br-skip-bits! br 8)))
               #f]
              [(92) (br-skip-bits! br 24) #f]
              [(97 100) (br-skip-bits! br 32) (br-skip-string! br 7) #f]
              [(99) (br-skip-bits! br 32) (br-skip-string! br 7) (br-skip-string! br 7) #f]
              [(101) (br-skip-bits! br 4) #f]
              [(102)
               (br-skip-bits! br 2)
               (br-skip-string! br 8)
               (when (br-read-bool! br) (br-skip-string! br 7))
               (when (br-read-bool! br) (br-skip-string! br 8))
               (when (br-read-bool! br) (br-skip-blob! br 40))
               (br-skip-bits! br 1)
               (when (br-read-bool! br) (br-skip-bits! br 4))
               #f]
              [(103) (br-skip-bits! br 2) (when (br-read-bool! br) (br-skip-bits! br 32)) #f]
              [(104) ; ECmdUpdateTargetPoint
               (define rx (br-read-bits! br 20))
               (define ry (br-read-bits! br 20))
               (br-skip-bits! br 32)
               (define last-c (hash-ref user-last-cmd uid #(other 9901 #f 0)))
               (define raw-id (vector-ref last-c 1))
               (define active-sel (vector-ref (get-cgs uid) 10))
               (define sel-types
                 (if (hash? utag->type)
                     (filter values (map (lambda (u) (hash-ref utag->type u #f)) active-sel))
                     '()))
               (define ab-kind
                 (if (= raw-id 9901)
                     'other
                     (classify-replay-abil base-build
                                           (vector-ref last-c 2)
                                           (vector-ref last-c 3)
                                           'point #f sel-types)))
               (fairplay-trace-ev gl* uid 'cmd
                                  (list ab-kind 'point (/ rx 4096.0) (/ ry 4096.0) 0
                                        active-sel raw-id))]
              [(105) ; ECmdUpdateTargetUnit
               (br-skip-bits! br 24)
               (define ut (br-read-bits! br 32))
               (br-skip-bits! br 16)
               (when (br-read-bool! br) (br-skip-bits! br 4))
               (when (br-read-bool! br) (br-skip-bits! br 4))
               (define rx (br-read-bits! br 20))
               (define ry (br-read-bits! br 20))
               (br-skip-bits! br 32)
               (define last-c (hash-ref user-last-cmd uid #(other 9902 #f 0)))
               (define raw-id (vector-ref last-c 1))
               (define active-sel (vector-ref (get-cgs uid) 10))
               (define sel-types
                 (if (hash? utag->type)
                     (filter values (map (lambda (u) (hash-ref utag->type u #f)) active-sel))
                     '()))
               (define tgt-type
                 (and (hash? utag->type) (> ut 0) (hash-ref utag->type ut #f)))
               (define ab-kind
                 (if (= raw-id 9902)
                     'other
                     (classify-replay-abil base-build
                                           (vector-ref last-c 2)
                                           (vector-ref last-c 3)
                                           'unit tgt-type sel-types)))
               (fairplay-trace-ev gl* uid 'cmd
                                  (list ab-kind 'unit (/ rx 4096.0) (/ ry 4096.0) ut
                                        active-sel raw-id))]
              [(106) (br-skip-bits! br 80) #f]
              [(109) (br-skip-bits! br 24) (br-skip-string! br 8) (br-skip-string! br 8) #f]
              [(113) (br-skip-bits! br 5) #f]
              [else (error 'parse-game-events "Unsupported event ~a" ev-id)]))
          (br-align! br)
          (loop gl* (if maybe-ev (cons maybe-ev evs) evs))))))

(define (parse-fairplay-game-events raw-bytes base-build max-expected-gl [utag->type #f]
                                    [utag->cocoon-spans #f])
  (define specs
    (cond
      [(>= base-build 80949) '((27 #t) (26 #t))]
      [(>= base-build 74071) '((26 #t) (27 #t) (25 #t))]
      [(>= base-build 60321) '((25 #t) (26 #t) (25 #f) (24 #f) (23 #f))]
      [else '((25 #f) (24 #f) (23 #f) (22 #f) (26 #t))]))
  (for/or ([sp (in-list specs)])
    (with-handlers ([exn:fail? (lambda (_) #f)])
      (define evs
        (parse-game-events-stream raw-bytes (car sp) (cadr sp) base-build utag->type utag->cocoon-spans))
      (define last-gl (if (null? evs) 0 (fairplay-trace-ev-gl (last evs))))
      (and (<= last-gl (+ max-expected-gl 224)) evs))))

;; =============================================================================
;; 3. Controller Step-Result -> SC2 Replay Trace Converter
;; =============================================================================

;; Strict lockstep global-hotkey NoTarget macro & morph table shared with Layer 4.5
(define GLOBAL-MACRO-NONE-ABILITY-IDS GLOBAL-HOTKEY-NONE-IDS)

(define (wire-ab-id->abil-kind ab-id tk)
  (cond
    [(memv ab-id '(166 295 298 1183 3666)) 'worker-gather]
    [(memv ab-id '(167 296 299 1184 3667)) 'worker-return]
    [(and (= ab-id 3690) (eq? tk 'point)) 'rally-workers]
    [(memv ab-id '(16 17 19 20 3794 3795)) 'move]
    [(memv ab-id '(18 3793)) 'hold]
    [(memv ab-id '(23 24 25 3674)) 'attack]
    [(and (eq? tk 'none) (set-member? GLOBAL-MACRO-NONE-ABILITY-IDS ab-id)) 'global-macro]
    [(eq? (classify-ability-locality ab-id tk) 'viewport-screen) 'viewport-action]
    [else 'global-macro]))

;; Converts `(listof (cons frame fairplay-step-result))` into exact SC2 replay
;; `fairplay-trace-ev` records (including synthetic Raw-API `sel-delta` whenever
;; `unit-tags` changes!).
(define (controller-step-results->trace-events frame+results
                                               #:uid [uid 0]
                                               #:initial-cam-xy [init-cam '(32.0 . 32.0)])
  (define evs (list (fairplay-trace-ev 0 uid 'cam-update (list (car init-cam) (cdr init-cam)))))
  (define cur-sel '())
  (for ([fr+res (in-list frame+results)])
    (define gl (car fr+res))
    (define res (cdr fr+res))
    (define cam (fairplay-step-result-wire-camera-action res))
    (for ([cmd (in-list (fairplay-step-result-wire-unit-commands res))])
      (define tags (fairplay-unit-cmd-unit-tags cmd))
      (unless (equal? tags cur-sel)
        (set! cur-sel tags)
        (set! evs (cons (fairplay-trace-ev gl uid 'sel-delta (list 10 tags)) evs)))
      (define ab-id (fairplay-unit-cmd-ability-id cmd))
      (define tk (fairplay-unit-cmd-target-kind cmd))
      (define ak (wire-ab-id->abil-kind ab-id tk))
      (set! evs
            (cons (fairplay-trace-ev gl uid 'cmd
                                     (list ak tk
                                           (fairplay-unit-cmd-target-x cmd)
                                           (fairplay-unit-cmd-target-y cmd)
                                           (fairplay-unit-cmd-target-unit-tag cmd)
                                           tags
                                           ab-id))
                  evs)))
    ;; Live SC2 stamps ActionRawUnitCommand (ECmd at obs+1) before ActionRawCameraMove (ECameraUpdate at obs+2)
    (when (fairplay-camera-move? cam)
      (set! evs (cons (fairplay-trace-ev gl uid 'cam-update
                                         (list (fairplay-camera-move-cam-x cam)
                                               (fairplay-camera-move-cam-y cam)))
                      evs))))
  (reverse evs))

;; =============================================================================
;; 4. FP-2 .. FP-8: Dynamic Event-Trace Fair-Play Verifier
;; =============================================================================

(define (sliding-window-max-rate gls-and-weights max-gl window-loops step-loops scale-to-min)
  (cond
    [(or (null? gls-and-weights) (<= max-gl 0)) 0.0]
    [(<= max-gl window-loops)
     (define tot (for/sum ([p (in-list gls-and-weights)]) (cdr p)))
     (* (exact->inexact tot) scale-to-min)]
    [else
     (define vec (list->vector gls-and-weights))
     (define n (vector-length vec))
     (let loop ([w-start 0] [left 0] [right 0] [cur-sum 0] [best 0.0])
       (cond
         [(> (+ w-start window-loops) max-gl) best]
         [else
          (define w-end (+ w-start window-loops))
          (define-values (r* sum1)
            (let rloop ([r right] [s cur-sum])
              (if (and (< r n) (<= (car (vector-ref vec r)) w-end))
                  (rloop (add1 r) (+ s (cdr (vector-ref vec r))))
                  (values r s))))
          (define-values (l* sum2)
            (let lloop ([l left] [s sum1])
              (if (and (< l r*) (<= (car (vector-ref vec l)) w-start))
                  (lloop (add1 l) (- s (cdr (vector-ref vec l))))
                  (values l s))))
          (define rate (* (exact->inexact sum2) scale-to-min))
          (loop (+ w-start step-loops) l* r* sum2 (max best rate))]))]))

(define (audit-event-trace-fairplay trace-evs max-gl
                                    #:uid [target-uid 0]
                                    #:initial-cam-xy [init-cam '(32.0 . 32.0)]
                                    #:worker-tags [worker-tags-set #f]
                                    #:non-combat-tags [non-combat-tags-set #f]
                                    #:combat-tags [combat-tags-set #f]
                                    #:mineral-tags [mineral-tags-set #f]
                                    #:player-th-coords [player-th-coords #f]
                                    #:enemy-th-coords [enemy-th-coords '()]
                                    #:combat-army-count [combat-army-count 0]
                                    #:combat-count-timeline [combat-count-timeline #f]
                                    #:min-fixation-dt [min-fixation-dt 4]
                                    #:bot-log-cap-drops [bot-log-cap-drops 0]
                                    #:strict-bot? [strict-bot? #t])
  (define player-evs
    (filter (lambda (e) (= (fairplay-trace-ev-uid e) target-uid)) trace-evs))

  (define (th-entry-xy e)
    (if (vector? e)
        (values (vector-ref e 2) (vector-ref e 3))
        (values (car e) (cdr e))))
  (define (th-entry-alive-at? e gl)
    (if (vector? e)
        (and (<= (vector-ref e 0) gl) (<= gl (vector-ref e 1)))
        #t))
  (define distinct-player-th-cnt
    (if (list? player-th-coords)
        (length
         (for/fold ([acc '()]) ([e (in-list player-th-coords)])
           (define-values (px py) (th-entry-xy e))
           (if (ormap (lambda (q) (< (fairplay-dist2d px py (car q) (cdr q)) 10.0)) acc)
               acc
               (cons (cons px py) acc))))
        2))

  ;; Group by loop to detect same-loop Raw-API selection prefixes & active commands
  (define loop-has-cmd (make-hasheqv))
  (define loop-has-cmd-or-cg (make-hasheqv))
  (for ([ev (in-list player-evs)])
    (define k (fairplay-trace-ev-kind ev))
    (when (eq? k 'cmd)
      (hash-set! loop-has-cmd (fairplay-trace-ev-gl ev) #t)
      (hash-set! loop-has-cmd-or-cg (fairplay-trace-ev-gl ev) #t))
    (when (eq? k 'cg-update)
      (hash-set! loop-has-cmd-or-cg (fairplay-trace-ev-gl ev) #t)))

  (define apm-weighted '())
  (define epm-weighted '())
  (define spm-jump-gls '())
  (define total-apm 0)
  (define total-epm 0)
  (define total-cmds 0)
  (define dup-cmd-spam 0)

  ;; Camera tracking
  (define cam-x (exact->inexact (car init-cam)))
  (define cam-y (exact->inexact (cdr init-cam)))
  (define last-jump-gl -100)
  (define short-dwell-violations 0)
  (define fixation-lock-violations 0)
  (define offscreen-viewport-violations 0)

  ;; Harvest & drill tracking (per unit_tag!)
  (define worker-last-move-gl (make-hasheqv))
  (define worker-decel-cycle-gls (make-hasheqv))
  (define worker-mining-patch (make-hasheqv))
  (define worker-last-gather-gl (make-hasheqv))
  (define decel-skips 0)
  (define rhythmic-decel-cycles 0)
  (define loop0-gather-splits 0)
  (define early-5s-gather-cmds 0)
  (define opening-bounce-overrides 0)
  (define drill-stack-violations 0)

  ;; Batching & EPM dedup tracking
  (define last-sel-sig #f)
  (define last-sel-gl -1000)
  (define last-cmd-gl-by-sig (make-hash))
  (define combat-batch-sizes '())
  (define tl-rem (if (list? combat-count-timeline) combat-count-timeline #f))
  (define cur-live-combat-cnt (if tl-rem 0 combat-army-count))

  (define (advance-live-combat-cnt! gl)
    (when tl-rem
      (let loop ([rem tl-rem] [c cur-live-combat-cnt])
        (cond
          [(and (pair? rem) (<= (caar rem) gl))
           (loop (cdr rem) (cdar rem))]
          [else
           (set! tl-rem rem)
           (set! cur-live-combat-cnt c)]))))

  (define (is-worker-tag? t ab-kind)
    (if (generic-set? worker-tags-set)
        (set-member? worker-tags-set t)
        (memq ab-kind '(worker-gather worker-return))))

  (define (is-mineral-target? ttag)
    (if (generic-set? mineral-tags-set)
        (set-member? mineral-tags-set ttag)
        (> ttag 0)))

  (for ([ev (in-list player-evs)])
    (define gl (fairplay-trace-ev-gl ev))
    (case (fairplay-trace-ev-kind ev)
      [(cam-update)
       (match-define (list nx ny) (fairplay-trace-ev-data ev))
       (define d (fairplay-dist2d cam-x cam-y nx ny))
       (define dt (- gl last-jump-gl))
       (cond
         [(and (>= dt FAIRPLAY-SPM-MIN-DT-LOOPS)
               (>= d FAIRPLAY-SPM-MIN-JUMP-TILES))
          (when (and (>= last-jump-gl 0) (< dt FAIRPLAY-MIN-SACCADE-DWELL-LOOPS))
            (set! short-dwell-violations (add1 short-dwell-violations)))
          (set! last-jump-gl gl)
          (set! spm-jump-gls (cons (cons gl 1) spm-jump-gls))
          (set! cam-x nx)
          (set! cam-y ny)]
         [else
          (set! cam-x nx)
          (set! cam-y ny)])]

      [(sel-delta)
       (define d (fairplay-trace-ev-data ev))
       (define cg-id (car d))
       (define new-sel (cadr d))
       (define passive-cand? (and (>= (length d) 3) (caddr d)))
       (define passive-sel?
         (or (and (= cg-id 10) (null? new-sel))
             (and (= cg-id 10)
                  passive-cand?
                  (not (hash-ref loop-has-cmd-or-cg gl #f)))))
       ;; Exclude synthetic empty CG 10 restores & passive server combat-death / Cocoon-Egg shrinks
       (unless passive-sel?
         (set! total-apm (add1 total-apm))
         (set! apm-weighted (cons (cons gl 1) apm-weighted)))
       (when (and (not passive-sel?)
                  (not (hash-ref loop-has-cmd gl #f))
                  (= cg-id 10)
                  (pair? new-sel))
         (define s-sig (if (<= (length new-sel) 8) new-sel (take new-sel 8)))
         (when (or (not (equal? s-sig last-sel-sig))
                   (> (- gl last-sel-gl) 16))
           (set! total-epm (add1 total-epm))
           (set! epm-weighted (cons (cons gl 1) epm-weighted))
           (set! last-sel-sig s-sig)
           (set! last-sel-gl gl)))]

      [(cg-update)
       (match-define (list _cg-idx upd-op _act) (fairplay-trace-ev-data ev))
       (set! total-apm (add1 total-apm))
       (set! apm-weighted (cons (cons gl 1) apm-weighted))
       (when (memv upd-op '(0 1 4 5))
         (set! total-epm (add1 total-epm))
         (set! epm-weighted (cons (cons gl 1) epm-weighted)))]

      [(cmd)
       (match-define (list ab-kind tk tx ty ttag sel raw-id) (fairplay-trace-ev-data ev))
       (set! total-apm (add1 total-apm))
       (set! total-cmds (add1 total-cmds))
       (set! apm-weighted (cons (cons gl 1) apm-weighted))

       ;; EPM & duplicate spam check (16-loop / 2.0t signature)
       (define sel-sig (if (<= (length sel) 8) sel (take sel 8)))
       (define sig
         (case tk
           [(point)
            (list 'pt sel-sig raw-id
                  (inexact->exact (round (/ tx 2.0)))
                  (inexact->exact (round (/ ty 2.0))))]
           [(unit)
            (list 'u sel-sig raw-id ttag)]
           [else
            (list 'n sel-sig raw-id)]))
       (define prev-sig-gl (hash-ref last-cmd-gl-by-sig sig -9999))
       (cond
         [(> (- gl prev-sig-gl) 16)
          (set! total-epm (add1 total-epm))
          (set! epm-weighted (cons (cons gl 1) epm-weighted))
          (hash-set! last-cmd-gl-by-sig sig gl)]
         [else
          ;; Exclude Archon 1766 / Warp-Ins 1413..1419 from duplicate spam count
          (unless (or (= raw-id 1766) (<= 1413 raw-id 1419))
            (set! dup-cmd-spam (add1 dup-cmd-spam)))])

       ;; FP-2: Per-worker Move/Hold -> Gather/Return decel-skip & explicit Return check
       (when (memq ab-kind '(move hold))
         (for ([u (in-list sel)] #:when (is-worker-tag? u ab-kind))
           (hash-set! worker-last-move-gl u gl)))

       (when (memq ab-kind '(worker-gather worker-return))
         (when (and (eq? ab-kind 'worker-return) strict-bot?)
           ;; Explicit HARVEST_RETURN override on mining workers
           (for ([u (in-list sel)] #:when (hash-has-key? worker-mining-patch u))
             (set! decel-skips (add1 decel-skips))))
         (for ([u (in-list sel)])
           (define wm (hash-ref worker-last-move-gl u #f))
           (when (and wm (>= (- gl wm) 1) (<= (- gl wm) 28))
             (hash-remove! worker-last-move-gl u)
             (set! decel-skips (add1 decel-skips))
             (when (<= (- gl wm) 24)
               (define prev-cycles
                 (filter (lambda (pgl) (<= (- gl pgl) 560)) ; physics: 25.0s (560f = ~5-6 harvest trips) speed-mine window
                         (hash-ref worker-decel-cycle-gls u '())))
               (when (or (null? prev-cycles)
                         (>= (- gl (car prev-cycles)) 40)) ; physics: >=40f (1.79s) separates distinct harvest trips vs single human click flurry
                 (define recent (cons gl prev-cycles))
                 (hash-set! worker-decel-cycle-gls u recent)
                 (when (>= (length recent) 4) ; physics: >=4 distinct harvest-trip Move->Gather cycles in 25s = speed-mining loop
                   (set! rhythmic-decel-cycles (add1 rhythmic-decel-cycles))))))))

       ;; FP-3: Opening loop-0 split & <= 336f anti-bounce close-patch lock
       (when (eq? ab-kind 'worker-gather)
         (when (= gl 0)
           (set! loop0-gather-splits (add1 loop0-gather-splits)))
         (when (and (>= gl 1) (<= gl 112))
           (set! early-5s-gather-cmds (add1 early-5s-gather-cmds)))
         (when (and (<= gl 336) (is-mineral-target? ttag))
           (for ([u (in-list sel)])
             (define prev-patch (hash-ref worker-mining-patch u #f))
             (when (and prev-patch (> ttag 0) (not (= prev-patch ttag)))
               (set! opening-bounce-overrides (add1 opening-bounce-overrides)))
             (when (> ttag 0)
               (hash-set! worker-mining-patch u ttag))))
         (for ([u (in-list sel)])
           (hash-set! worker-last-gather-gl u gl))
         ;; FP-4a: Enemy-TownHall mineral-walk phase-drill (alive enemy TH within 18.0t, not within 15.0t of alive own TH)
         (when (and (or (not (= tx 0.0)) (not (= ty 0.0)))
                    (pair? enemy-th-coords)
                    (ormap (lambda (eth)
                             (and (th-entry-alive-at? eth gl)
                                  (let-values ([(ex ey) (th-entry-xy eth)])
                                    (<= (fairplay-dist2d tx ty ex ey) 18.0))))
                           enemy-th-coords)
                    (not (and (list? player-th-coords)
                              (pair? player-th-coords)
                              (ormap (lambda (pth)
                                       (and (th-entry-alive-at? pth gl)
                                            (let-values ([(px py) (th-entry-xy pth)])
                                              (<= (fairplay-dist2d tx ty px py) 15.0))))
                                     player-th-coords))))
           (set! drill-stack-violations (add1 drill-stack-violations))))

       ;; FP-4b: >= 3 workers switching 3666 (Gather) -> 23 (Attack) within <= 16 loops
       (when (eq? ab-kind 'attack)
         (define drilled-cnt
           (count (lambda (u)
                    (define ggl (hash-ref worker-last-gather-gl u #f))
                    (and ggl (>= (- gl ggl) 0) (<= (- gl ggl) 16)))
                  sel))
         (when (>= drilled-cnt 3)
           (set! drill-stack-violations (add1 drill-stack-violations))))

       ;; FP-7b & FP-8a: Viewport locality & post-jump visual fixation check
       (define requires-vp?
         (or (memq ab-kind '(worker-gather viewport-action))
             (and (eq? ab-kind 'attack) (eq? tk 'unit))))
       (when requires-vp?
         (when (and (>= last-jump-gl 0) (< (- gl last-jump-gl) min-fixation-dt))
           (set! fixation-lock-violations (add1 fixation-lock-violations)))
         (when (or (not (= tx 0.0)) (not (= ty 0.0)))
           ;; 24x18 viewport + 2.0t unit-radius / smooth-edge tolerance -> 28.0 x 22.0
           (unless (in-fairplay-viewport? cam-x cam-y tx ty 28.0 22.0)
             (set! offscreen-viewport-violations (add1 offscreen-viewport-violations)))))

       ;; FP-8b: Combat Move/Attack batching size when live combat army >= 8
       (advance-live-combat-cnt! gl)
       (define (is-worker-sel-tag? u)
         (and (generic-set? worker-tags-set) (set-member? worker-tags-set u)))
       (define (is-non-combat-sel-tag? u)
         (or (is-worker-sel-tag? u)
             (and (generic-set? non-combat-tags-set) (set-member? non-combat-tags-set u))))
       (define (is-pure-combat-sel-tag? u)
         (and (not (is-non-combat-sel-tag? u))
              (or (not (generic-set? combat-tags-set))
                  (set-member? combat-tags-set u))))
       (when (and (memq ab-kind '(move attack))
                  (pair? sel)
                  (>= cur-live-combat-cnt 8)
                  (or (and (not (ormap is-non-combat-sel-tag? sel))
                           (or (not (generic-set? combat-tags-set))
                               (andmap (lambda (u) (set-member? combat-tags-set u)) sel)))
                      (and (not (ormap is-worker-sel-tag? sel))
                           (>= (count is-pure-combat-sel-tag? sel) 2))))
         (set! combat-batch-sizes (cons (length sel) combat-batch-sizes)))]))

  (define eff-loops (max 1 max-gl))
  (define mins (/ (exact->inexact eff-loops) 1344.0))
  (define apm-chron (reverse apm-weighted))
  (define epm-chron (reverse epm-weighted))
  (define spm-chron (reverse spm-jump-gls))

  (define mean-apm (if (>= max-gl 672) (/ (exact->inexact total-apm) mins) 0.0))
  (define mean-epm (if (>= max-gl 672) (/ (exact->inexact total-epm) mins) 0.0))
  (define mean-spm (if (>= max-gl 672) (/ (exact->inexact (length spm-chron)) mins) 0.0))

  (define peak-60s-apm (sliding-window-max-rate apm-chron max-gl 1344 22 1.0))
  (define peak-5s-apm (sliding-window-max-rate apm-chron max-gl 112 11 12.0))
  (define peak-60s-epm (sliding-window-max-rate epm-chron max-gl 1344 22 1.0))
  (define peak-60s-spm (sliding-window-max-rate spm-chron max-gl 1344 22 1.0))

  (define epm-apm-ratio
    (if (> total-apm 0)
        (/ (exact->inexact total-epm) (exact->inexact total-apm))
        1.0))
  (define dup-spam-pct
    (if (> total-cmds 0)
        (* 100.0 (/ (exact->inexact dup-cmd-spam) (exact->inexact total-cmds)))
        0.0))

  (define avg-combat-batch
    (if (pair? combat-batch-sizes)
        (/ (exact->inexact (apply + combat-batch-sizes))
           (exact->inexact (length combat-batch-sizes)))
        0.0))
  (define single-unit-combat-pct
    (if (pair? combat-batch-sizes)
        (* 100.0 (/ (exact->inexact (count (lambda (k) (= k 1)) combat-batch-sizes))
                    (exact->inexact (length combat-batch-sizes))))
        0.0))

  (define fp2-ok? (if strict-bot? (= decel-skips 0) (= rhythmic-decel-cycles 0)))
  (define fp3-ok? (and (= loop0-gather-splits 0)
                       (<= early-5s-gather-cmds 6)
                       (if strict-bot? (= opening-bounce-overrides 0) (<= opening-bounce-overrides 3))))
  (define fp4-ok? (if strict-bot? (= drill-stack-violations 0) (<= drill-stack-violations 6)))
  (define fp5-ok? (and (<= mean-apm 480.0)
                       (<= peak-60s-apm 700.0)
                       (<= peak-5s-apm 1450.0)))
  (define fp6-ok? (and (<= mean-epm 300.0)
                       (<= peak-60s-epm 340.0)
                       (or (< total-apm 20) (>= epm-apm-ratio 0.35))
                       (<= dup-spam-pct 28.0)))
  (define fp7-ok? (and (<= mean-spm (if (< max-gl 4032) 64.0 48.0)) ; pro-data: <=48.0 match-wide SPM (>=3m); <=64.0 on <3m clips
                       (<= peak-60s-spm 80.0)
                       (or (< max-gl 5376)
                           (< distinct-player-th-cnt 2)
                           (null? spm-chron)
                           (>= mean-spm 6.0))
                       (or (not strict-bot?) (= short-dwell-violations 0))
                       (or (not strict-bot?) (= fixation-lock-violations 0))))
  (define fp8-ok? (and (or (not strict-bot?) (= offscreen-viewport-violations 0))
                       (or (< combat-army-count 8)
                           (null? combat-batch-sizes)
                           (and (>= avg-combat-batch 4.0)
                                (<= single-unit-combat-pct 20.0)))
                       (< bot-log-cap-drops 200)))

  (define pro-envelope-pass?
    (and (>= max-gl 672) fp2-ok? fp3-ok? fp5-ok? fp6-ok? fp7-ok? fp8-ok?))

  (define all-pass?
    (if strict-bot?
        (and fp2-ok? fp3-ok? fp4-ok? fp5-ok? fp6-ok? fp7-ok? fp8-ok?)
        ;; Human pro calibration mode: verifies parser integrity & reports empirical stats
        (>= max-gl 672)))

  (hasheq 'pass all-pass?
          'pro_envelope_pass pro-envelope-pass?
          'strict_bot strict-bot?
          'duration_loops max-gl
          'metrics
          (hasheq 'decel_skips decel-skips
                  'rhythmic_decel_cycles rhythmic-decel-cycles
                  'loop0_gather_splits loop0-gather-splits
                  'early_5s_gather_cmds early-5s-gather-cmds
                  'opening_bounce_overrides opening-bounce-overrides
                  'drill_stack_violations drill-stack-violations
                  'mean_apm (round2 mean-apm)
                  'peak_60s_apm (round2 peak-60s-apm)
                  'peak_5s_apm (round2 peak-5s-apm)
                  'mean_epm (round2 mean-epm)
                  'peak_60s_epm (round2 peak-60s-epm)
                  'epm_apm_ratio (round2 epm-apm-ratio)
                  'dup_spam_pct (round2 dup-spam-pct)
                  'mean_spm (round2 mean-spm)
                  'peak_60s_spm (round2 peak-60s-spm)
                  'short_dwell_violations short-dwell-violations
                  'fixation_lock_violations fixation-lock-violations
                  'offscreen_viewport_violations offscreen-viewport-violations
                  'avg_combat_batch_tags (round2 avg-combat-batch)
                  'single_unit_combat_pct (round2 single-unit-combat-pct)
                  'bot_log_cap_drops bot-log-cap-drops)
          'gates
          (hasheq 'FP2_MINERAL_DECEL_SKIPS fp2-ok?
                  'FP3_OPENING_SPLIT_AND_BOUNCE_LOCK fp3-ok?
                  'FP4_MINERAL_DRILL_STACKS fp4-ok?
                  'FP5_HUMAN_APM_AND_BURST fp5-ok?
                  'FP6_HUMAN_EPM_AND_SPAM_RATIO fp6-ok?
                  'FP7_HUMAN_SPM_AND_FIXATION_DWELL fp7-ok?
                  'FP8_VIEWPORT_LOCALITY_AND_BATCHING fp8-ok?)))

;; =============================================================================
;; 5. `.SC2Replay` MPQ Single-Pass Replay Fair-Play Auditor
;; =============================================================================

(define (read-replay-base-build path)
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (call-with-input-file path
      (lambda (in)
        (define hdr (read-bytes 1024 in))
        (cond
          [(or (eof-object? hdr) (< (bytes-length hdr) 32)) #f]
          [(not (bytes=? (subbytes hdr 0 4) #"MPQ\x1b")) #f]
          [else
           (define-values (dec _next) (decode-versioned hdr 16))
           (define ver (and (hash? dec) (hash-ref dec 1 #f)))
           (and (hash? ver) (hash-ref ver 5 #f))])))))

(define (audit-replay-fairplay path
                               #:mpq-files [pre-mpq #f]
                               #:bot-prefix [bot-prefix "Mothman"]
                               #:strict-all-players? [strict-all? #f])
  (define bb (or (read-replay-base-build path) 90000))
  (with-handlers ([exn:fail?
                   (lambda (ex)
                     (hasheq 'pass #f
                             'replay (path->string (simplify-path path))
                             'error (exn-message ex)))])
    (define mpq
      (or pre-mpq
          (read-mpq-files path #:filenames '("replay.details" "replay.tracker.events" "replay.game.events"))))
    (define det-raw (and mpq (hash-ref mpq "replay.details" #f)))
    (define trk-raw (and mpq (hash-ref mpq "replay.tracker.events" #f)))
    (define gev-raw (and mpq (hash-ref mpq "replay.game.events" #f)))
    (cond
      [(or (not det-raw) (not trk-raw) (not gev-raw))
       (hasheq 'pass #f
               'replay (path->string (simplify-path path))
               'error "missing-mpq-streams")]
      [else
       (define-values (details _) (decode-versioned det-raw 0))
       (define plist (if (hash? details) (hash-ref details 0 '()) '()))
       (define trk-evs (decode-tracker-stream trk-raw))
       (define max-gl (if (null? trk-evs) 0 (caar (reverse trk-evs))))

       (define non-combat-type-names
         '("Drone" "DroneBurrowed" "SCV" "Probe" "MULE" "Larva" "Egg"
           "Overlord" "OverlordTransport" "Overseer" "OverseerSiegeMode"
           "Observer" "ObserverSiegeMode" "Raven" "Medivac"
           "WarpPrism" "WarpPrismPhasing" "Queen" "QueenBurrowed"
           "Oracle" "HighTemplar" "Sentry" "Ghost"
           "Infestor" "InfestorBurrowed" "Viper"
           "SwarmHostMP" "SwarmHostBurrowedMP"
           "Disruptor" "DisruptorPhased" "AdeptPhaseShift"
           "SpineCrawlerUprooted" "SporeCrawlerUprooted"
           "Changeling" "ChangelingZealot" "ChangelingMarine"
           "ChangelingMarineShield" "ChangelingZergling" "ChangelingZerglingWings"))
       (define true-combat-type-names
         '("Zealot" "Stalker" "Adept" "Sentry" "Immortal" "Phoenix" "VoidRay"
           "Oracle" "DarkTemplar" "Colossus" "Disruptor" "HighTemplar" "Archon"
           "Carrier" "Tempest" "Mothership"
           "Marine" "Marauder" "Reaper" "Hellion" "HellionTank"
           "WidowMine" "WidowMineBurrowed" "Cyclone" "SiegeTank" "SiegeTankSieged"
           "VikingFighter" "VikingAssault" "Liberator" "LiberatorAG" "Banshee"
           "Ghost" "Thor" "ThorAP" "Battlecruiser"
           "Zergling" "ZerglingBurrowed" "Baneling" "BanelingBurrowed"
           "Roach" "RoachBurrowed" "Ravager" "RavagerBurrowed"
           "Hydralisk" "HydraliskBurrowed" "Mutalisk" "Corruptor"
           "Infestor" "InfestorBurrowed" "SwarmHostMP" "SwarmHostBurrowedMP"
           "LurkerMP" "LurkerMPBurrowed" "Ultralisk" "UltraliskBurrowed"
           "BroodLord" "Viper"))
       (define th-type-names
         '("Hatchery" "Lair" "Hive"
           "CommandCenter" "OrbitalCommand" "PlanetaryFortress"
           "Nexus"))

       (define uid->pid (make-hasheqv))
       (define slot->pid (make-hasheqv))
       (define pid->start-xy (make-hasheqv))
       (define pid->th-vecs (make-hasheqv))
       (define th-utag->vec (make-hasheqv))
       (define pid->worker-tags (make-hasheqv))
       (define pid->non-combat-tags (make-hasheqv))
       (define pid->combat-tags (make-hasheqv))
       (define pid->live-combat-cnt (make-hasheqv))
       (define pid->peak-combat-cnt (make-hasheqv))
       (define pid->combat-tl-rev (make-hasheqv))
       (define combat-tag->pid (make-hasheqv))
       (define utag->owner (make-hasheqv))
       (define utag->pos (make-hasheqv))
       (define utag->active-cocoon-start (make-hasheqv))
       (define utag->cocoon-spans (make-hasheqv))
       (define mineral-tags (mutable-seteqv))
       (define utag->type (make-hasheqv))

       (define (is-cocoon-or-egg-name? nm)
         (or (string-contains? nm "Cocoon")
             (string-contains? nm "Egg")))

       (define (apply-unit-type-for-owner! utag cp uname gl ux uy)
         (hash-set! utag->type utag uname)
         (cond
           [(is-cocoon-or-egg-name? uname)
            (unless (hash-has-key? utag->active-cocoon-start utag)
              (hash-set! utag->active-cocoon-start utag gl))]
           [(hash-has-key? utag->active-cocoon-start utag)
            (define sgl (hash-ref utag->active-cocoon-start utag))
            (hash-remove! utag->active-cocoon-start utag)
            (hash-update! utag->cocoon-spans utag
                          (lambda (ls) (cons (cons sgl (+ gl 4)) ls))
                          '())])
         (when (> cp 0)
           (when (and (member uname th-type-names)
                      (not (hash-has-key? th-utag->vec utag)))
             (define tv (vector gl +inf.0 ux uy))
             (hash-set! th-utag->vec utag tv)
             (hash-update! pid->th-vecs cp (lambda (ls) (cons tv ls)) '()))
           (when (member uname '("Drone" "DroneBurrowed" "SCV" "Probe"))
             (define s (hash-ref! pid->worker-tags cp (lambda () (mutable-seteqv))))
             (set-add! s utag))
           (define ncs (hash-ref! pid->non-combat-tags cp (lambda () (mutable-seteqv))))
           (if (or (member uname non-combat-type-names)
                   (is-cocoon-or-egg-name? uname))
               (set-add! ncs utag)
               (set-remove! ncs utag))
           (when (member uname true-combat-type-names)
             (set-add! (hash-ref! pid->combat-tags cp (lambda () (mutable-seteqv))) utag))
           (when (and (member uname true-combat-type-names)
                      (not (hash-has-key? combat-tag->pid utag)))
             (hash-set! combat-tag->pid utag cp)
             (define next-c (add1 (hash-ref pid->live-combat-cnt cp 0)))
             (hash-set! pid->live-combat-cnt cp next-c)
             (when (> next-c (hash-ref pid->peak-combat-cnt cp 0))
               (hash-set! pid->peak-combat-cnt cp next-c))
             (hash-update! pid->combat-tl-rev cp (lambda (ls) (cons (cons gl next-c) ls)) '()))))

       (for ([e (in-list trk-evs)])
         (define gl (car e))
         (define eid (cadr e))
         (define p (caddr e))
         (case eid
           [(9)
            (define pid (hash-ref p 0 #f))
            (define uid (hash-ref p 2 #f))
            (define slot (hash-ref p 3 #f))
            (when (and pid uid) (hash-set! uid->pid uid pid))
            (when (and pid (exact-integer? slot)) (hash-set! slot->pid slot pid))]
           [(1 6)
            (define idx (hash-ref p 0 0))
            (define rec (hash-ref p 1 0))
            (define utag (+ (arithmetic-shift idx 18) rec))
            (define uname (bytes->utf8 (hash-ref p 2 #"")))
            (define cp (hash-ref p 3 0))
            (define ux (exact->inexact (hash-ref p 5 0)))
            (define uy (exact->inexact (hash-ref p 6 0)))
            (unless (hash-has-key? utag->type utag)
              (hash-set! utag->owner utag cp)
              (hash-set! utag->pos utag (cons ux uy))
              (cond
                [(= cp 0)
                 (hash-set! utag->type utag uname)
                 (when (string-contains? uname "Mineral")
                   (set-add! mineral-tags utag))]
                [(> cp 0)
                 (when (and (<= gl 16)
                            (member uname '("Hatchery" "CommandCenter" "Nexus")))
                   (hash-set! pid->start-xy cp (cons ux uy)))
                 (apply-unit-type-for-owner! utag cp uname gl ux uy)]))]
           [(4)
            (define utag (+ (arithmetic-shift (hash-ref p 0 0) 18) (hash-ref p 1 0)))
            (define uname (bytes->utf8 (hash-ref p 2 #"")))
            (define cp (hash-ref utag->owner utag 0))
            (define pos (hash-ref utag->pos utag '(0.0 . 0.0)))
            (apply-unit-type-for-owner! utag cp uname gl (car pos) (cdr pos))]
           [(2)
            (define utag (+ (arithmetic-shift (hash-ref p 0 0) 18) (hash-ref p 1 0)))
            (let ([thv (hash-ref th-utag->vec utag #f)])
              (when thv (vector-set! thv 1 gl)))
            (when (hash-has-key? utag->active-cocoon-start utag)
              (define sgl (hash-ref utag->active-cocoon-start utag))
              (hash-remove! utag->active-cocoon-start utag)
              (hash-update! utag->cocoon-spans utag
                            (lambda (ls) (cons (cons sgl (+ gl 4)) ls))
                            '()))
            (define owner-cp (hash-ref combat-tag->pid utag #f))
            (when owner-cp
              (hash-remove! combat-tag->pid utag)
              (define next-c (max 0 (sub1 (hash-ref pid->live-combat-cnt owner-cp 0))))
              (hash-set! pid->live-combat-cnt owner-cp next-c)
              (hash-update! pid->combat-tl-rev owner-cp (lambda (ls) (cons (cons gl next-c) ls)) '()))]))

       (for ([(utag sgl) (in-hash utag->active-cocoon-start)])
         (hash-update! utag->cocoon-spans utag
                       (lambda (ls) (cons (cons sgl +inf.0) ls))
                       '()))

       (define pid->uid (make-hasheqv))
       (for ([(u p) (in-hash uid->pid)])
         (hash-set! pid->uid p u))
       (when (zero? (hash-count pid->uid))
         (hash-set! pid->uid 1 0)
         (hash-set! pid->uid 2 1))

       (define pid->name (make-hasheqv))
       (for ([pl (in-list plist)] [sidx (in-naturals)] #:when (hash? pl))
         (define pid (hash-ref slot->pid sidx (add1 sidx)))
         (hash-set! pid->name pid (bytes->utf8 (hash-ref pl 0 #""))))

       (define trace-evs
         (or (parse-fairplay-game-events gev-raw bb max-gl utag->type utag->cocoon-spans) '()))
       (define pfx-low (string-downcase bot-prefix))

       (define player-reports
         (for/list ([pid (in-list (sort (hash-keys pid->start-xy) <))])
           (define nm (hash-ref pid->name pid (format "P~a" pid)))
           (define is-bot?
             (or strict-all?
                 (and (> (string-length pfx-low) 0)
                      (string-contains? (string-downcase nm) pfx-low))))
           (define own-ths
             (reverse (hash-ref pid->th-vecs pid '())))
           (define opp-ths
             (apply append
                    (for/list ([(op ths) (in-hash pid->th-vecs)]
                               #:when (not (= op pid)))
                      (reverse ths))))
           (define rep
             (audit-event-trace-fairplay
              trace-evs max-gl
              #:uid (hash-ref pid->uid pid (sub1 pid))
              #:initial-cam-xy (hash-ref pid->start-xy pid '(32.0 . 32.0))
              #:worker-tags (hash-ref pid->worker-tags pid #f)
              #:non-combat-tags (hash-ref pid->non-combat-tags pid #f)
              #:combat-tags (hash-ref pid->combat-tags pid #f)
              #:mineral-tags mineral-tags
              #:player-th-coords own-ths
              #:enemy-th-coords opp-ths
              #:combat-army-count (hash-ref pid->peak-combat-cnt pid 0)
              #:combat-count-timeline (reverse (hash-ref pid->combat-tl-rev pid '()))
              #:min-fixation-dt 3 ; physics: SC2_x64 stamps ECameraUpdate at obs_loop+2 and ECmd at obs_loop+1, so a 4-loop bot wait yields replay gl delta = 3
              #:strict-bot? is-bot?))
           (hash-set (hash-set rep 'player nm) 'pid pid)))

       (define pass?
         (and (pair? trace-evs)
              (andmap (lambda (r) (hash-ref r 'pass #f)) player-reports)))
       (hasheq 'pass pass?
               'replay (path->string (simplify-path path))
               'base_build bb
               'duration_loops max-gl
               'events_decoded (length trace-evs)
               'players player-reports)])))

(define (audit-replay-path-or-dir target
                                  #:bot-prefix [bot-prefix "Mothman"]
                                  #:limit [limit #f]
                                  #:strict-all-players? [strict-all? #f])
  (define replay-files
    (cond
      [(file-exists? target) (list (simplify-path target))]
      [(directory-exists? target)
       (sort (find-files (lambda (f) (string-suffix? (path->string f) ".SC2Replay")) target)
             path<?)]
      [else '()]))
  (define selected
    (if (and limit (> limit 0) (> (length replay-files) limit))
        (take replay-files limit)
        replay-files))
  (define reports
    (for/list ([rf (in-list selected)])
      (audit-replay-fairplay rf
                             #:bot-prefix bot-prefix
                             #:strict-all-players? strict-all?)))
  (define pass? (and (pair? reports) (andmap (lambda (r) (hash-ref r 'pass #f)) reports)))
  (hasheq 'pass pass?
          'replays_checked (length reports)
          'replays_passed (count (lambda (r) (hash-ref r 'pass #f)) reports)
          'reports reports))

;; =============================================================================
;; 6. CLI Entrypoint
;; =============================================================================

(module+ main
  (define do-static? #f)
  (define do-static-v2? #f)
  (define replay-target #f)
  (define bot-prefix "Mothman")
  (define replay-limit #f)
  (define strict-all? #f)
  (define json-out #f)

  (command-line
   #:program "audit-human-fairplay"
   #:once-each
   [("--static") "Run full-repo FP-1 static fair-play & dash gate"
                 (set! do-static? #t)]
   [("--static-v2") "Run Wave 2.1 clean-sheet FP-1 static & layering gate"
                    (set! do-static-v2? #t)]
   [("--replays" "--replay") path "Audit a .SC2Replay file or directory of replays"
                             (set! replay-target path)]
   [("--bot-prefix") pfx "Bot player substring for strict FP-2..FP-8 checks (default: Mothman)"
                     (set! bot-prefix pfx)]
   [("--limit") n "Max replays to scan in directory"
                (set! replay-limit (string->number n))]
   [("--strict-all-players") "Enforce strict bot FP-2..FP-8 thresholds on all players"
                             (set! strict-all? #t)]
   [("--json") out "Write structured JSON report to path"
               (set! json-out out)])

  (when (and (not do-static?) (not do-static-v2?) (not replay-target))
    (set! do-static-v2? #t))

  (define static-res
    (cond
      [do-static? (audit-static-fairplay #f #:v2-only? #f)]
      [do-static-v2? (audit-static-fairplay #f #:v2-only? #t)]
      [else #f]))

  (define replay-res
    (and replay-target
         (audit-replay-path-or-dir replay-target
                                   #:bot-prefix bot-prefix
                                   #:limit replay-limit
                                   #:strict-all-players? strict-all?)))

  (define overall-pass?
    (and (or (not static-res) (hash-ref static-res 'pass #f))
         (or (not replay-res) (hash-ref replay-res 'pass #f))))

  (define summary
    (hasheq 'pass overall-pass?
            'static static-res
            'replays replay-res))

  (when json-out
    (call-with-output-file json-out
      (lambda (out) (write-json summary out))
      #:exists 'replace))

  (when static-res
    (printf "[FAIRPLAY_STATIC] pass=~a files=~a banned=~a layering=~a em_dash=~a en_dash=~a\n"
            (hash-ref static-res 'pass)
            (hash-ref static-res 'files_scanned)
            (hash-ref static-res 'banned_exploit_hits)
            (hash-ref static-res 'fairplay_layering_hits)
            (hash-ref static-res 'em_dash_hits)
            (hash-ref static-res 'en_dash_hits)))

  (when replay-res
    (printf "[FAIRPLAY_REPLAYS] pass=~a passed=~a/~a\n"
            (hash-ref replay-res 'pass)
            (hash-ref replay-res 'replays_passed)
            (hash-ref replay-res 'replays_checked)))

  (exit (if overall-pass? 0 1)))
