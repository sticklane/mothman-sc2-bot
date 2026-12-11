#lang racket/base

;; =============================================================================
;; tests/sc2-proto-full-audit-test.rkt
;; Permanent Automated SC2 Protobuf, Wire Schema & Multi-Layer ID Audit Suite
;; =============================================================================
;;
;; Parses `data/proto/*.proto` and `data/proto/*_id.py` directly at test time
;; and verifies:
;;   1. Every protobuf Request/Action/Response encoder & decoder matches exact
;;      field numbers and wire types `(field << 3) | wire_type` from `.proto`.
;;   2. Submessage slice bounds safety in `decode-varint` and ResponseQuery
;;      field-2 vs field-3 separation.
;;   3. 100% of `lib/sc2-tech-graph.rkt` units, structures, morphs, addons,
;;      expansions, and upgrades resolve cleanly across ALL 5 Racket layers:
;;      human-attention-controller <-> bot-runtime <-> sc2-typed-commands <->
;;      sc2-proto-wire-verifier <-> sc2-protobuf-ws, with ZERO silent drops.
;;   4. 100% target-mode parity between `sc2-typed-commands.rkt` and
;;      `sc2-proto-wire-verifier.rkt` across all canonical abilities, plus
;;      `GLOBAL-HOTKEY-NONE-IDS` coverage for all global production/research.
;;   5. `register-sc2-response-data!` live SC2 4.10.0 & 5.0+ dynamic overlays
;;      (Armory Plating 864..866 vs 2297..2299, Caduceus Reactor 792 vs 1535,
;;       Advanced Ballistics 805 vs 1533, Shield Battery 3765 vs 4113, shifted
;;       upgrade IDs >= 290).
;;   6. Zero collisions and 100% ground-truth membership for `SC2-UNIT-ID->SYM`,
;;      `SC2-UPGRADE-ID->SYM`, `SC2-BUFF-ID->SYM`, `SC2-EFFECT-ID->SYM`, and
;;      all canonical outbound ability IDs.

(require racket/file
         racket/list
         racket/match
         racket/math
         racket/path
         racket/runtime-path
         racket/set
         racket/string
         "../lib/sc2-protobuf-ws.rkt"
         "../lib/sc2-typed-commands.rkt"
         "../lib/sc2-proto-wire-verifier.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/bot-runtime.rkt"
         "../lib/macro/engine.rkt"
         "../lib/sc2-tech-graph.rkt"
         "../lib/sc2-game-constants.rkt")

(define-runtime-path HERE ".")
(define REPO-ROOT (simplify-path (build-path HERE "..")))
(define PROTO-DIR (build-path REPO-ROOT "data" "proto"))

;; -----------------------------------------------------------------------------
;; Minimal Self-Contained Test Harness
;; -----------------------------------------------------------------------------

(define pass-count 0)
(define fail-count 0)
(define start-ms (current-inexact-milliseconds))

(define (check-true name cond?)
  (if cond?
      (set! pass-count (add1 pass-count))
      (begin
        (set! fail-count (add1 fail-count))
        (eprintf "[FAIL] ~a\n" name))))

(define (check-equal name actual expected)
  (if (equal? actual expected)
      (set! pass-count (add1 pass-count))
      (begin
        (set! fail-count (add1 fail-count))
        (eprintf "[FAIL] ~a: expected ~s, got ~s\n" name expected actual))))

;; -----------------------------------------------------------------------------
;; 1. Direct Ground-Truth Parsers for `data/proto/*.proto` & `data/proto/*_id.py`
;; -----------------------------------------------------------------------------

(define (parse-py-enum-table filename)
  (define p (build-path PROTO-DIR filename))
  (define id->name (make-hasheqv))
  (define name->id (make-hash))
  (for ([line (in-list (file->lines p))])
    (define m (regexp-match #px"^\\s+([A-Z0-9_]+)\\s*=\\s*([0-9]+)" line))
    (when m
      (define nm (second m))
      (define id (string->number (third m)))
      (hash-set! id->name id nm)
      (hash-set! name->id nm id)))
  (values id->name name->id))

(define-values (GT-ABILITY-ID->NAME GT-ABILITY-NAME->ID) (parse-py-enum-table "ability_id.py"))
(define-values (GT-UNIT-ID->NAME GT-UNIT-NAME->ID) (parse-py-enum-table "unit_typeid.py"))
(define-values (GT-UPGRADE-ID->NAME GT-UPGRADE-NAME->ID) (parse-py-enum-table "upgrade_id.py"))
(define-values (GT-BUFF-ID->NAME GT-BUFF-NAME->ID) (parse-py-enum-table "buff_id.py"))
(define-values (GT-EFFECT-ID->NAME GT-EFFECT-NAME->ID) (parse-py-enum-table "effect_id.py"))

(check-true "gt-ability-table-populated" (> (hash-count GT-ABILITY-ID->NAME) 1300))
(check-true "gt-unit-table-populated" (> (hash-count GT-UNIT-ID->NAME) 1900))
(check-true "gt-upgrade-table-populated" (> (hash-count GT-UPGRADE-ID->NAME) 290))
(check-true "gt-buff-table-populated" (> (hash-count GT-BUFF-ID->NAME) 290))
(check-true "gt-effect-table-populated" (>= (hash-count GT-EFFECT-ID->NAME) 13))

;; Parses all `message` and `enum` definitions from `data/proto/*.proto` into:
;;   proto-msgs: hash[msg-name -> hasheqv[field-num -> (list field-type field-name)]]
;;   proto-enums: set[enum-short-name]
(define (parse-proto-schemas)
  (define msgs (make-hash))
  (define enums (mutable-set))
  (for ([fname (in-list '("common.proto" "raw.proto" "ui.proto" "data.proto"
                          "query.proto" "score.proto" "error.proto" "sc2api.proto"))])
    (define p (build-path PROTO-DIR fname))
    (define stack '()) ;; list of (cons kind name)
    (for ([raw-line (in-list (file->lines p))])
      (define line (string-trim (regexp-replace #rx"//.*$" raw-line "")))
      (unless (string=? line "")
        (cond
          [(regexp-match #px"^message\\s+(\\w+)\\s*\\{" line)
           => (lambda (m)
                (define mname (second m))
                (set! stack (cons (cons 'msg mname) stack))
                (unless (hash-has-key? msgs mname)
                  (hash-set! msgs mname (make-hasheqv))))]
          [(regexp-match #px"^enum\\s+(\\w+)\\s*\\{" line)
           => (lambda (m)
                (define ename (second m))
                (set! stack (cons (cons 'enum ename) stack))
                (set-add! enums ename))]
          [(regexp-match #px"^oneof\\s+(\\w+)\\s*\\{" line)
           => (lambda (m)
                (set! stack (cons (cons 'oneof (second m)) stack)))]
          [(string-prefix? line "}")
           (when (pair? stack)
             (set! stack (cdr stack)))]
          [(and (pair? stack) (memq (caar stack) '(msg oneof)))
           (define cur-msg
             (for/first ([entry (in-list stack)] #:when (eq? (car entry) 'msg))
               (cdr entry)))
           (define mf
             (regexp-match
              #px"^(?:(optional|repeated|required)\\s+)?([A-Za-z0-9_.]+)\\s+(\\w+)\\s*=\\s*([0-9]+)"
              line))
           (when (and cur-msg mf)
             (define flabel (or (second mf) "oneof"))
             (define ftype (third mf))
             (define fname (fourth mf))
             (define fnum (string->number (fifth mf)))
             (hash-set! (hash-ref msgs cur-msg) fnum (list flabel ftype fname)))]))))
  (values msgs enums))

(define-values (PROTO-MSGS PROTO-ENUMS) (parse-proto-schemas))
(check-true "proto-schemas-parsed" (> (hash-count PROTO-MSGS) 100))

(define (proto-type->wire-type ftype)
  (cond
    [(member ftype '("int32" "int64" "uint32" "uint64" "sint32" "sint64" "bool")) 0]
    [(member ftype '("fixed64" "sfixed64" "double")) 1]
    [(member ftype '("string" "bytes")) 2]
    [(member ftype '("fixed32" "sfixed32" "float")) 5]
    [(set-member? PROTO-ENUMS ftype) 0]
    [else 2]))

;; Recursively verifies that EVERY `(field-num, wire-type)` encoded in `bstr`
;; exists in `PROTO-MSGS[msg-name]` with the exact expected wire type!
(define (verify-wire-matches-proto-schema! label msg-name bstr)
  (define spec (hash-ref PROTO-MSGS msg-name #f))
  (check-true (format "~a-schema-exists-~a" label msg-name) (hash? spec))
  (when spec
    (define fields (decode-protobuf-message bstr))
    (for ([entry (in-list fields)])
      (match-define (list fnum wtype val) entry)
      (define fspec (hash-ref spec fnum #f))
      (check-true (format "~a-~a-field-~a-defined" label msg-name fnum) (pair? fspec))
      (when fspec
        (define flabel (first fspec))
        (define ftype (second fspec))
        (define exp-wt (proto-type->wire-type ftype))
        (define packed-scalar? (and (string=? flabel "repeated") (= exp-wt 0) (= wtype 2)))
        (check-true (format "~a-~a-field-~a-wtype" label msg-name fnum)
                    (or (= wtype exp-wt) packed-scalar?))
        ;; Recurse into known submessage types (skip string/bytes/packed-scalar/opaque DebugCommand)
        (when (and (= wtype 2)
                   (not packed-scalar?)
                   (not (member ftype '("string" "bytes")))
                   (hash-has-key? PROTO-MSGS ftype))
          (verify-wire-matches-proto-schema! label ftype val))))))

;; -----------------------------------------------------------------------------
;; 2. Exhaustive Outbound `Request` & `Action` Wire Schema Audit vs `.proto`
;; -----------------------------------------------------------------------------

(define req-create-local
  (make-request-create-game #:map-path "Simple64.SC2Map"
                            #:our-race 'Terran
                            #:computer-race 'Zerg
                            #:computer-difficulty 'VeryHard
                            #:disable-fog? #t
                            #:random-seed 42
                            #:realtime? #f
                            #:id 101))
(define req-create-bnet
  (make-request-create-game #:battlenet-map-name "Alcyone LE"
                            #:player-setups '((1 Protoss #f "Mothman") (2 Terran Hard))
                            #:id 102))
(define req-join-race
  (make-request-join-game #:race 'Zerg
                          #:server-ports '(5000 . 5001)
                          #:client-ports '((5002 . 5003))
                          #:shared-port 5004
                          #:player-name "Mothman"
                          #:host-ip "127.0.0.1"
                          #:id 103))
(define req-join-obs
  (make-request-join-game #:observed-player-id 1 #:id 104))
(define req-leave (make-request-leave-game #:id 105))
(define req-quit (make-request-quit #:id 106))
(define req-ginfo (make-request-game-info #:id 107))
(define req-obs (make-request-observation #:disable-fog? #t #:game-loop 224 #:id 108))
(define req-step (make-request-step 4 #:id 109))
(define req-data (make-request-data #:id 110))
(define req-query
  (make-request-query-placement
   (list (sc2-query-placement 321 44.5 52.5 9001)
         (sc2-query-placement 881 48.0 54.0 #f))
   #:ignore-resource-requirements? #t
   #:id 111))
(define req-save (make-request-save-replay #:id 112))
(define req-ping (make-request-ping #:id 113))
(define req-debug
  (make-request-debug
   (list '(create-unit marine 1 40.0 40.0 2)
         '(kill-unit (9001 9002))
         '(test-process exit 10))
   #:id 114))

(define req-action-full
  (make-request-action
   (list (sc2-raw-unit-command 42 #f 0 '(7001) #f) ; Baneling Explode (42)
         (sc2-raw-unit-command 1628 (sc2-point2d 50.5 60.5) 0 '(7002) #t) ; EMP Point
         (sc2-raw-unit-command 3765 #f 7004 '(7003) #f) ; SC2 4.10 Shield Battery Restore
         (sc2-raw-unit-command 1766 #f 0 '(7005 7006) #f) ; Archon Merge
         (WireToggleAutocast (lookup-autocast-ability 3765)
                             (make-non-empty-unit-tags '(7003)))
         (sc2-raw-camera-move 64.0 64.0 10.0)
         (sc2-ui-control-group 2 4)
         (sc2-chat-action 2 "glhf"))
   #:id 115))

(for ([pair (in-list (list (cons "create-local" req-create-local)
                           (cons "create-bnet" req-create-bnet)
                           (cons "join-race" req-join-race)
                           (cons "join-obs" req-join-obs)
                           (cons "leave" req-leave)
                           (cons "quit" req-quit)
                           (cons "game-info" req-ginfo)
                           (cons "observation" req-obs)
                           (cons "step" req-step)
                           (cons "data" req-data)
                           (cons "query" req-query)
                           (cons "save-replay" req-save)
                           (cons "ping" req-ping)
                           (cons "debug" req-debug)
                           (cons "action-full" req-action-full)))])
  (define lbl (car pair))
  (define bs (cdr pair))
  (define-values (ok? info) (verify-sc2-request-bytes bs))
  (check-true (format "wire-verifier-accepts-~a (~s)" lbl info) ok?)
  (verify-wire-matches-proto-schema! lbl "Request" bs))

;; -----------------------------------------------------------------------------
;; 3. Inbound `Response` Wire Decoder Audit vs `.proto` (All Decoded Messages)
;; -----------------------------------------------------------------------------

;; 3A. ResponseQuery: verify field 2 (`abilities`) is NOT misparsed as field 3 (`placements`)!
(let* ([avail-abil (bytes-append (encode-int32 1 16) (encode-bool 2 #t))]
       [resp-avail (bytes-append (encode-submessage-field 1 avail-abil)
                                 (encode-uint64 2 9001)
                                 (encode-uint32 3 48))]
       [resp-place-ok (encode-int32 1 1)] ; ActionResult.Success = 1
       [resp-place-bad (encode-int32 1 44)] ; ActionResult.CantBuildLocationInvalid = 44
       [rq-body (bytes-append (encode-submessage-field 2 resp-avail)
                              (encode-submessage-field 3 resp-place-ok)
                              (encode-submessage-field 3 resp-place-bad))]
       [resp-bytes (bytes-append (encode-submessage-field 14 rq-body)
                                 (encode-uint32 97 201)
                                 (encode-int32 99 3))])
  (verify-wire-matches-proto-schema! "resp-query" "Response" resp-bytes)
  (define dec (decode-sc2-response resp-bytes))
  (check-equal "resp-query-id" (sc2-response-id dec) 201)
  (check-equal "resp-query-status" (sc2-response-status dec) 'in-game)
  (check-equal "resp-query-placements-ignores-field-2-abilities"
               (sc2-response-query-placements dec) '(1 44)))

;; 3B. ResponseObservation with full Unit, Order, Passenger, RallyTarget, Effect, PowerSource, Event, ActionError, Chat, Result
(let* ([order-bs (bytes-append (encode-uint32 1 23)
                               (encode-submessage-field 2 (encode-point3d 70.0 80.0 10.0))
                               (encode-float32 4 0.5))]
       [pax-bs (bytes-append (encode-uint64 1 8801)
                             (encode-float32 2 45.0)
                             (encode-float32 3 45.0)
                             (encode-float32 4 0.0)
                             (encode-float32 5 0.0)
                             (encode-uint32 6 48)
                             (encode-float32 7 0.0)
                             (encode-float32 8 0.0))]
       [rally-bs (bytes-append (encode-submessage-field 1 (encode-point3d 42.0 43.0 8.0))
                               (encode-uint64 2 8802))]
       [packed-buffs (encode-bytes-field 27 (bytes-append (encode-varint 27) (encode-varint 281)))]
       [unit-bs (bytes-append
                 (encode-int32 1 1) ; Visible
                 (encode-int32 2 1) ; Self
                 (encode-uint64 3 8800)
                 (encode-uint32 4 54) ; Medivac
                 (encode-int32 5 1)
                 (encode-submessage-field 6 (encode-point3d 33.5 44.5 11.0))
                 (encode-float32 7 1.5)
                 (encode-float32 8 0.75)
                 (encode-float32 9 1.0)
                 (encode-int32 10 3) ; NotCloaked
                 (encode-bool 11 #t)
                 (encode-bool 12 #t)
                 (encode-bool 13 #f)
                 (encode-float32 14 140.0)
                 (encode-float32 15 150.0)
                 (encode-float32 16 0.0)
                 (encode-float32 17 75.0)
                 (encode-int32 18 0)
                 (encode-int32 19 0)
                 (encode-bool 20 #t)
                 (encode-bool 21 #f)
                 (encode-submessage-field 22 order-bs)
                 (encode-uint64 23 0)
                 (encode-submessage-field 24 pax-bs)
                 (encode-int32 25 1)
                 (encode-int32 26 8)
                 packed-buffs
                 (encode-int32 28 0)
                 (encode-int32 29 0)
                 (encode-float32 30 0.25)
                 (encode-uint64 34 8899)
                 (encode-bool 35 #t)
                 (encode-float32 36 0.0)
                 (encode-float32 37 200.0)
                 (encode-bool 38 #f)
                 (encode-bool 39 #t)
                 (encode-int32 40 2)
                 (encode-int32 41 1)
                 (encode-int32 42 0)
                 (encode-submessage-field 45 rally-bs))]
       [ps-bs (bytes-append (encode-submessage-field 1 (encode-point3d 30.0 30.0 10.0))
                            (encode-float32 2 6.5)
                            (encode-uint64 3 8900))]
       [praw-bs (bytes-append (encode-submessage-field 1 ps-bs)
                              (encode-submessage-field 2 (encode-point3d 35.0 35.0 0.0))
                              (encode-uint32 3 15))] ; Stimpack upgrade 15
       [eff-bs (bytes-append (encode-uint32 1 1) ; PsiStorm
                             (encode-submessage-field 2 (encode-point2d 50.0 50.0))
                             (encode-int32 3 4)
                             (encode-int32 4 2)
                             (encode-float32 5 1.5))]
       [ev-bs (encode-uint64 1 8799)]
       [oraw-bs (bytes-append (encode-submessage-field 1 praw-bs)
                              (encode-submessage-field 2 unit-bs)
                              (encode-submessage-field 4 ev-bs)
                              (encode-submessage-field 5 eff-bs))]
       [pc-bs (bytes-append (encode-uint32 1 1) (encode-uint32 2 325) (encode-uint32 3 175)
                            (encode-uint32 4 46) (encode-uint32 5 38) (encode-uint32 6 16)
                            (encode-uint32 7 22) (encode-uint32 8 1) (encode-uint32 9 8)
                            (encode-uint32 10 2) (encode-uint32 11 3))]
       [obs-bs (bytes-append (encode-submessage-field 1 pc-bs)
                             (encode-submessage-field 5 oraw-bs)
                             (encode-uint32 9 1234)
                             (encode-int32 10 20))] ; UpgradeComplete = 20
       [aerr-bs (bytes-append (encode-uint64 1 8800) (encode-uint64 2 386) (encode-int32 3 17))]
       [pres-bs (bytes-append (encode-uint32 1 1) (encode-int32 2 1))]
       [chat-bs (bytes-append (encode-uint32 1 2) (encode-string-field 2 "gg"))]
       [robs-bs (bytes-append (encode-submessage-field 2 aerr-bs)
                              (encode-submessage-field 3 obs-bs)
                              (encode-submessage-field 4 pres-bs)
                              (encode-submessage-field 5 chat-bs))]
       [resp-bs (bytes-append (encode-submessage-field 10 robs-bs)
                              (encode-uint32 97 202)
                              (encode-int32 99 3))])
  (verify-wire-matches-proto-schema! "resp-obs-full" "Response" resp-bs)
  (define dec (decode-sc2-response resp-bs))
  (define obs (sc2-response-observation dec))
  (define u (first (sc2-observation-units obs)))
  (check-equal "resp-obs-loop" (sc2-observation-game-loop obs) 1234)
  (check-equal "resp-obs-minerals" (sc2-player-common-minerals (sc2-observation-player-common obs)) 325)
  (check-equal "resp-obs-upgrades" (sc2-observation-upgrade-ids obs) '(15))
  (check-equal "resp-obs-dead" (sc2-observation-dead-unit-tags obs) '(8799))
  (check-equal "resp-obs-alerts" (sc2-observation-alerts obs) '(20))
  (check-equal "resp-obs-unit-buffs-packed" (sc2-unit-buff-ids u) '(27 281))
  (check-equal "resp-obs-unit-cargo" (sc2-unit-cargo-space-taken u) 1)
  (check-equal "resp-obs-unit-pax-type" (sc2-passenger-unit-unit-type (first (sc2-unit-passengers u))) 48)
  (check-equal "resp-obs-unit-rally-tag" (hash-ref (first (sc2-unit-rally-targets u)) 'tag) 8802)
  (check-equal "resp-obs-unit-atk-upg" (sc2-unit-attack-upgrade-level u) 2)
  (check-equal "resp-obs-unit-engaged" (sc2-unit-engaged-target-tag u) 8899))

;; 3C. Submessage slice-bounds safety in `decode-varint`
(let* ([truncated-submsg #"\x08\x80"] ;; field 1 varint with hanging continuation bit
       [parent-bytes (bytes-append truncated-submsg #"\x01\x02")])
  (define threw?
    (with-handlers ([exn:fail? (lambda (_e) #t)])
      (decode-protobuf-message parent-bytes 0 2)
      #f))
  (check-true "decode-varint-respects-slice-end-boundary" threw?))

;; 3D. Remaining Response messages: CreateGame, JoinGame, GameInfo, Action, Step, Data, SaveReplay, Ping
(let* ([cg-resp (bytes-append (encode-submessage-field 1 (bytes-append (encode-int32 1 2) (encode-string-field 2 "bad path")))
                              (encode-int32 99 1))]
       [jg-resp (bytes-append (encode-submessage-field 2 (bytes-append (encode-uint32 1 1) (encode-int32 2 0)))
                              (encode-int32 99 3))]
       [sz-bs (bytes-append (encode-int32 1 16) (encode-int32 2 16))]
       [img-bs (bytes-append (encode-int32 1 8) (encode-submessage-field 2 sz-bs) (encode-bytes-field 3 (make-bytes 256 128)))]
       [rect-bs (bytes-append (encode-submessage-field 1 (bytes-append (encode-int32 1 2) (encode-int32 2 2)))
                              (encode-submessage-field 2 (bytes-append (encode-int32 1 14) (encode-int32 2 14))))]
       [sraw-bs (bytes-append (encode-submessage-field 1 sz-bs)
                              (encode-submessage-field 2 img-bs)
                              (encode-submessage-field 3 img-bs)
                              (encode-submessage-field 4 img-bs)
                              (encode-submessage-field 5 rect-bs)
                              (encode-submessage-field 6 (encode-point2d 8.0 8.0)))]
       [pinfo-bs (bytes-append (encode-uint32 1 1) (encode-int32 2 1) (encode-int32 3 1) (encode-int32 4 1) (encode-string-field 6 "Mothman"))]
       [gi-resp (bytes-append (encode-submessage-field 9 (bytes-append (encode-string-field 1 "AuditMap")
                                                                       (encode-string-field 2 "AuditMap.SC2Map")
                                                                       (encode-submessage-field 3 pinfo-bs)
                                                                       (encode-submessage-field 4 sraw-bs)))
                              (encode-int32 99 3))]
       [act-resp (bytes-append (encode-submessage-field 11 (bytes-append (encode-int32 1 1) (encode-int32 1 9)))
                               (encode-int32 99 3))]
       [step-resp (bytes-append (encode-submessage-field 12 (encode-uint32 1 512))
                                (encode-int32 99 3))]
       [ab-data-bs (bytes-append (encode-uint32 1 864) (encode-string-field 2 "ArmoryResearch")
                                 (encode-string-field 5 "VehicleAndShipPlating1") (encode-bool 8 #t)
                                 (encode-int32 9 1) (encode-bool 10 #f) (encode-bool 11 #f)
                                 (encode-bool 12 #f) (encode-float32 13 0.0) (encode-float32 15 0.0))]
       [dbonus-bs (bytes-append (encode-int32 1 2) (encode-float32 2 10.0))]
       [wpn-bs (bytes-append (encode-int32 1 1) (encode-float32 2 6.0) (encode-submessage-field 3 dbonus-bs)
                             (encode-uint32 4 1) (encode-float32 5 5.0) (encode-float32 6 0.61))]
       [ut-data-bs (bytes-append (encode-uint32 1 48) (encode-string-field 2 "Marine") (encode-bool 3 #t)
                                 (encode-uint32 4 1) (encode-int32 8 1) (encode-int32 8 3)
                                 (encode-float32 9 3.15) (encode-float32 10 0.0) (encode-submessage-field 11 wpn-bs)
                                 (encode-uint32 12 50) (encode-uint32 13 0) (encode-float32 14 1.0)
                                 (encode-uint32 15 560) (encode-float32 17 400.0) (encode-float32 18 0.0)
                                 (encode-uint32 23 21) (encode-bool 24 #f) (encode-float32 25 9.0))]
       [up-data-bs (bytes-append (encode-uint32 1 116) (encode-string-field 2 "TerranVehicleAndShipArmorsLevel1")
                                 (encode-uint32 3 100) (encode-uint32 4 100) (encode-float32 5 2560.0) (encode-uint32 6 864))]
       [bf-data-bs (bytes-append (encode-uint32 1 27) (encode-string-field 2 "Stimpack"))]
       [ef-data-bs (bytes-append (encode-uint32 1 1) (encode-string-field 2 "PsiStormPersistent")
                                 (encode-string-field 3 "PsiStorm") (encode-float32 4 1.5))]
       [data-resp (bytes-append (encode-submessage-field 13 (bytes-append (encode-submessage-field 1 ab-data-bs)
                                                                          (encode-submessage-field 2 ut-data-bs)
                                                                          (encode-submessage-field 3 up-data-bs)
                                                                          (encode-submessage-field 4 bf-data-bs)
                                                                          (encode-submessage-field 5 ef-data-bs)))
                                (encode-int32 99 3))]
       [sr-resp (bytes-append (encode-submessage-field 15 (encode-bytes-field 1 #"MPQ\x1a"))
                              (encode-int32 99 5))]
       [ping-resp (bytes-append (encode-submessage-field 19 (bytes-append (encode-string-field 1 "4.10.0")
                                                                          (encode-string-field 2 "deadbeef")
                                                                          (encode-uint32 3 75689)
                                                                          (encode-uint32 4 75689)))
                                (encode-int32 99 1))])
  (for ([p (in-list (list (cons "resp-create" cg-resp) (cons "resp-join" jg-resp)
                          (cons "resp-ginfo" gi-resp) (cons "resp-action" act-resp)
                          (cons "resp-step" step-resp) (cons "resp-data" data-resp)
                          (cons "resp-save-replay" sr-resp) (cons "resp-ping" ping-resp)))])
    (verify-wire-matches-proto-schema! (car p) "Response" (cdr p)))
  (check-equal "decode-create-err" (hash-ref (sc2-response-create-game (decode-sc2-response cg-resp)) 'error) 2)
  (check-equal "decode-join-pid" (hash-ref (sc2-response-join-game (decode-sc2-response jg-resp)) 'player-id) 1)
  (check-equal "decode-ginfo-map" (sc2-game-info-map-name (sc2-response-game-info (decode-sc2-response gi-resp))) "AuditMap")
  (check-equal "decode-action-res" (sc2-response-action-results (decode-sc2-response act-resp)) '(1 9))
  (check-equal "decode-step-loop" (sc2-response-step-simulation-loop (decode-sc2-response step-resp)) 512)
  (define dec-d (sc2-response-data (decode-sc2-response data-resp)))
  (check-equal "decode-data-ab-id" (sc2-data-entry-id (first (sc2-data-abilities dec-d))) 864)
  (check-equal "decode-data-unit-id" (sc2-data-entry-id (first (sc2-data-units dec-d))) 48)
  (check-equal "decode-data-upg-id" (sc2-data-entry-id (first (sc2-data-upgrades dec-d))) 116)
  (check-equal "decode-data-buff-id" (sc2-data-entry-id (first (sc2-data-buffs dec-d))) 27)
  (check-equal "decode-data-eff-id" (sc2-data-entry-id (first (sc2-data-effects dec-d))) 1)
  (check-equal "decode-save-replay-bytes" (decode-response-save-replay-bytes sr-resp) #"MPQ\x1a")
  (check-equal "decode-ping-version" (hash-ref (sc2-response-ping (decode-sc2-response ping-resp)) 'game-version) "4.10.0"))

;; -----------------------------------------------------------------------------
;; 4. Target-Mode Parity (`sc2-typed-commands` <-> `sc2-proto-wire-verifier`)
;; -----------------------------------------------------------------------------

;; Every ability accepted by `sc2-typed-commands` MUST be accepted by `sc2-proto-wire-verifier`
;; under the exact same target mode (no silent disagreement like missing 42 or 2546!).
(let ([mismatches '()])
  (for ([ab-id (in-range 1 4200)])
    (unless (= ab-id 1766)
      (define tc-none? (and (lookup-no-target-ability ab-id) #t))
      (define tc-pt?   (and (lookup-point-target-ability ab-id) #t))
      (define tc-unit? (and (lookup-unit-target-ability ab-id) #t))
      (define tc-ac?   (and (lookup-autocast-ability ab-id) #t))
      (when tc-none?
        (define act (WireCmdNone (lookup-no-target-ability ab-id) (make-non-empty-unit-tags '(101)) #f))
        (define-values (ok? reason) (verify-sc2-action-bytes (encode-typed-sc2-action act)))
        (unless ok? (set! mismatches (cons (list 'none ab-id reason) mismatches))))
      (when tc-pt?
        (define act (WireCmdPoint (lookup-point-target-ability ab-id) (make-non-empty-unit-tags '(101)) (make-world-point2d 50.0 50.0) #f))
        (define-values (ok? reason) (verify-sc2-action-bytes (encode-typed-sc2-action act)))
        (unless ok? (set! mismatches (cons (list 'point ab-id reason) mismatches))))
      (when tc-unit?
        (define act (make-wire-cmd-unit (lookup-unit-target-ability ab-id) (make-non-empty-unit-tags '(101)) 202 #f))
        (define-values (ok? reason) (verify-sc2-action-bytes (encode-typed-sc2-action act)))
        (unless ok? (set! mismatches (cons (list 'unit ab-id reason) mismatches))))
      (when tc-ac?
        (define act (WireToggleAutocast (lookup-autocast-ability ab-id) (make-non-empty-unit-tags '(101))))
        (define-values (ok? reason) (verify-sc2-action-bytes (encode-typed-sc2-action act)))
        (unless ok? (set! mismatches (cons (list 'autocast ab-id reason) mismatches))))))
  (check-equal "typed-commands-vs-wire-verifier-target-mode-parity" mismatches '()))

;; Archon 1766 special rule: 2 distinct tags accepted, 1 tag rejected
(let ([archon-act (make-wire-cmd-archon 101 102 #f)])
  (define-values (ok? _info) (verify-sc2-action-bytes (encode-typed-sc2-action archon-act)))
  (check-true "archon-1766-2-tags-wire-ok" ok?)
  (check-equal "archon-1766-not-in-no-target" (lookup-no-target-ability 1766) #f))

;; -----------------------------------------------------------------------------
;; 5. 100% End-to-End `SC2-TECH-GRAPH` Audit Across ALL 5 Racket Layers
;; -----------------------------------------------------------------------------

(reset-sc2-live-response-data!)

(let ([tech-errors '()])
  (for ([node (in-list SC2-TECH-NODES-LIST)])
    (define sym (sc2-tech-node-id node))
    (define kind (sc2-tech-node-kind node))
    ;; 1. Layer 4.5 (`human-attention-controller.rkt`)
    (define hc-id (resolve-symbol-ability-id kind sym))
    ;; 2. Layer 1 (`sc2-protobuf-ws.rkt`)
    (define ws-id
      (case kind
        [(train) (train-symbol->ability-id sym)]
        [(build expand addon) (build-symbol->ability-id sym)]
        [(morph) (morph-symbol->ability-id sym)]
        [(research) (research-symbol->ability-id sym)]
        [else #f]))
    ;; 3. Layer 1 (`sc2-typed-commands.rkt` high-level S-exp parser)
    (define test-sexp
      (case kind
        [(train) (list 'train-unit 5001 sym)]
        [(expand) (list 'expand sym 60.0 60.0)]
        [(build) (list 'build sym 60.0 60.0)]
        [(addon) (list 'build sym)]
        [(morph) (if (eq? sym 'archon) (list 'morph '(5001 5002) 'archon) (list 'morph 5001 sym))]
        [(research) (list 'research sym)]
        [else #f]))
    (define parsed (parse-bot-action-sexp test-sexp))
    ;; 4. Ground truth membership in `data/proto/ability_id.py`
    (define in-gt? (and (exact-integer? hc-id) (hash-has-key? GT-ABILITY-ID->NAME hc-id)))
    ;; 5. Target kind + `bot-runtime.rkt` reverse projection (`fairplay-step-result->bot-sexps`)
    (define tkind
      (cond
        [(memq sym '(extractor refinery assimilator)) 'unit]
        [(memq kind '(build expand)) 'point]
        [else 'none]))
    (define fp-cmd
      (and (exact-integer? hc-id)
           (fairplay-unit-cmd
            hc-id
            tkind
            (if (eq? tkind 'point) 60.0 0.0)
            (if (eq? tkind 'point) 60.0 0.0)
            (if (eq? tkind 'unit) 6001 0)
            (if (= hc-id 1766) '(5001 5002) '(5001))
            #f)))
    (define projected
      (and fp-cmd
           (fairplay-step-result->bot-sexps
            (fairplay-step-result #f (list fp-cmd) #f #f))))
    (define dropped-to-raw-noop?
      (or (not (pair? projected))
          (and (pair? (car projected))
               (eq? (caar projected) 'noop)
               (pair? (cdar projected))
               (exact-integer? (cadar projected)))))
    ;; 6. Wire round-trip via `fairplay-step-result->typed-wire-actions` + `verify-sc2-action-bytes`
    (define wired
      (and fp-cmd
           (fairplay-step-result->typed-wire-actions
            (fairplay-step-result #f (list fp-cmd) #f #f))))
    (define wire-ok?
      (and (pair? wired)
           (let-values ([(ok? _r) (verify-sc2-action-bytes (encode-typed-sc2-action (car wired)))])
             ok?)))
    ;; 7. `GLOBAL-HOTKEY-NONE-IDS` check for all global NoTarget production/research/addons
    (define global-ok?
      (or (not (eq? tkind 'none))
          (= hc-id 1766)
          (and (set-member? GLOBAL-HOTKEY-NONE-IDS hc-id)
               (eq? (classify-ability-locality hc-id 'none) 'global-hotkey))))
    ;; 8. Unit / Upgrade ID table coverage
    (define entity-id-ok?
      (if (eq? kind 'research)
          (let ([uid (upgrade-symbol->sc2-id sym 0)])
            (and (> uid 0) (hash-has-key? GT-UPGRADE-ID->NAME uid)))
          (let ([utid (unit-symbol->sc2-id sym 0)])
            (and (> utid 0) (hash-has-key? GT-UNIT-ID->NAME utid)))))
    (unless (and (exact-integer? hc-id)
                 (equal? hc-id ws-id)
                 (TypedBotAction? parsed)
                 in-gt?
                 (not dropped-to-raw-noop?)
                 wire-ok?
                 global-ok?
                 entity-id-ok?)
      (set! tech-errors
            (cons (list sym kind hc-id ws-id (TypedBotAction? parsed) in-gt?
                        (not dropped-to-raw-noop?) wire-ok? global-ok? entity-id-ok?)
                  tech-errors))))
  (check-equal "all-193-sc2-tech-graph-nodes-end-to-end-5-layers" tech-errors '()))

;; Verify critical cross-layer fixes explicitly
(check-equal "spread-creep-tumor-unified-1733" (ability-symbol->sc2-id 'spread-creep-tumor) 1733)
(check-equal "build-creep-tumor-queen-1694-unclobbered" (sc2-id->ability-symbol 1694) 'build-creep-tumor-queen)
(check-equal "hc-hold-position-18-not-clobbered" (resolve-symbol-ability-id 'spell 'hold-position) 18)
(check-equal "hc-charge-1819-resolved" (resolve-symbol-ability-id 'spell 'charge) 1819)
(check-equal "ws-charge-1819-resolved" (ability-symbol->sc2-id 'charge) 1819)

;; Verify `fairplay-step-result->bot-sexps` handles general & legacy SC2 4.10 IDs with zero raw-int noop drops
(for ([spec (in-list '((3793 none hold-position)
                       (3794 point move)
                       (3795 point patrol)
                       (3674 point attack-pos)
                       (3674 unit attack-unit)
                       (805 none research)
                       (792 none research)
                       (651 none research)
                       (793 none research)
                       (1457 none research)
                       (2297 none research)
                       (2298 none research)
                       (2299 none research)
                       (80 none morph)
                       (2112 none morph)
                       (1819 unit cast-spell)
                       (3765 unit cast-spell)
                       (261 unit cast-spell)
                       (2368 point cast-spell)))])
  (match-define (list aid tk exp-head) spec)
  (define cmd
    (fairplay-unit-cmd aid tk
                       (if (eq? tk 'point) 50.0 0.0)
                       (if (eq? tk 'point) 50.0 0.0)
                       (if (eq? tk 'unit) 7001 0)
                       '(6001)
                       #f))
  (define sexps (fairplay-step-result->bot-sexps (fairplay-step-result #f (list cmd) #f #f)))
  (check-equal (format "bot-runtime-v2-projects-~a-~a" aid tk)
               (and (pair? sexps) (caar sexps))
               exp-head))

;; -----------------------------------------------------------------------------
;; 6. Live `register-sc2-response-data!` Dynamic Overlay Audit (SC2 4.10 vs 5.0+)
;; -----------------------------------------------------------------------------

;; 6A. SC2 4.10.0 profile: Armory Plating 864..866, Caduceus 792, Advanced Ballistics 805, Shield Battery 3765
(let* ([mk-ab (lambda (id avail? tgt)
                (sc2-ability-data-entry-rich id "" avail? 0 tgt #f #f #f 0.0 0.0))]
       [mk-up (lambda (id nm ab-id)
                (sc2-upgrade-data-entry id nm 100 100 2560.0 ab-id))]
       [data-410
        (sc2-data
         (list (mk-ab 864 #t 'none) (mk-ab 2297 #f 'none)
               (mk-ab 865 #t 'none) (mk-ab 2298 #f 'none)
               (mk-ab 866 #t 'none) (mk-ab 2299 #f 'none)
               (mk-ab 792 #t 'none) (mk-ab 1535 #f 'none)
               (mk-ab 805 #t 'none) (mk-ab 1533 #f 'none)
               (mk-ab 3765 #t 'unit) (mk-ab 4113 #f 'unit))
         '()
         (list (mk-up 116 "TerranVehicleAndShipArmorsLevel1" 2297)
               (mk-up 117 "TerranVehicleAndShipArmorsLevel2" 2298)
               (mk-up 118 "TerranVehicleAndShipArmorsLevel3" 2299)
               (mk-up 21 "MedivacCaduceusReactor" 1535)
               (mk-up 140 "LiberatorAGRangeUpgrade" 1533))
         '() '())])
  (register-sc2-response-data! data-410)
  (check-equal "live-410-armory-l1-prefers-864" (research-symbol->ability-id 'terran-vehicle-and-ship-plating-1) 864)
  (check-equal "live-410-armory-l2-prefers-865" (research-symbol->ability-id 'terran-vehicle-and-ship-plating-2) 865)
  (check-equal "live-410-armory-l3-prefers-866" (research-symbol->ability-id 'terran-vehicle-and-ship-plating-3) 866)
  (check-equal "live-410-hc-armory-l1-864" (resolve-symbol-ability-id 'research 'terran-vehicle-and-ship-plating-1) 864)
  (check-equal "live-410-caduceus-switches-to-792" (research-symbol->ability-id 'caduceus-reactor) 792)
  (check-equal "live-410-hc-caduceus-792" (resolve-symbol-ability-id 'research 'caduceus-reactor) 792)
  (check-true "live-410-caduceus-792-global-hotkey" (eq? (classify-ability-locality 792 'none) 'global-hotkey))
  (check-equal "live-410-adv-ballistics-switches-to-805" (research-symbol->ability-id 'advanced-ballistics) 805)
  (check-equal "live-410-hc-shield-battery-3765" (resolve-symbol-ability-id 'spell 'shield-battery-recharge) 3765)
  (reset-sc2-live-response-data!))

;; 6B. HotS / Alternate Swarm Armory Plating 2297..2299 + SC2 5.0+ Fusion Core 1533/1535 + Shield Battery 4113
(let* ([mk-ab (lambda (id avail? tgt)
                (sc2-ability-data-entry-rich id "" avail? 0 tgt #f #f #f 0.0 0.0))]
       [mk-up (lambda (id nm ab-id)
                (sc2-upgrade-data-entry id nm 100 100 2560.0 ab-id))]
       [data-alt
        (sc2-data
         (list (mk-ab 864 #f 'none) (mk-ab 2297 #t 'none)
               (mk-ab 865 #f 'none) (mk-ab 2298 #t 'none)
               (mk-ab 866 #f 'none) (mk-ab 2299 #t 'none)
               (mk-ab 792 #f 'none) (mk-ab 1535 #t 'none)
               (mk-ab 805 #f 'none) (mk-ab 1533 #t 'none)
               (mk-ab 3765 #f 'unit) (mk-ab 4113 #t 'unit))
         '()
         (list (mk-up 116 "TerranVehicleAndShipArmorsLevel1" 864)
               (mk-up 117 "TerranVehicleAndShipArmorsLevel2" 865)
               (mk-up 118 "TerranVehicleAndShipArmorsLevel3" 866)
               (mk-up 21 "MedivacCaduceusReactor" 792)
               (mk-up 140 "LiberatorAGRangeUpgrade" 805)
               (mk-up 299 "AmorphousArmorcloud" 1457)
               (mk-up 300 "InterferenceMatrix" 807))
         '() '())])
  (register-sc2-response-data! data-alt)
  (check-equal "live-alt-armory-l1-fallback-2297" (research-symbol->ability-id 'terran-vehicle-and-ship-plating-1) 2297)
  (check-equal "live-alt-armory-l2-fallback-2298" (research-symbol->ability-id 'terran-vehicle-and-ship-plating-2) 2298)
  (check-equal "live-alt-armory-l3-fallback-2299" (research-symbol->ability-id 'terran-vehicle-and-ship-plating-3) 2299)
  (check-equal "live-50-caduceus-1535" (research-symbol->ability-id 'caduceus-reactor) 1535)
  (check-equal "live-50-adv-ballistics-1533" (research-symbol->ability-id 'advanced-ballistics) 1533)
  (check-equal "live-50-microbial-shroud-1457" (research-symbol->ability-id 'microbial-shroud) 1457)
  (check-equal "live-50-hc-shield-battery-4113" (resolve-symbol-ability-id 'spell 'shield-battery-recharge) 4113)
  (reset-sc2-live-response-data!))

;; W69 Ghost 562 / Thor / Battlecruiser live ResponseData require_attached=#f regression & round-trip:
;; SC2 UnitTypeData has a single tech_requirement field (GhostAcademy=26, Armory=29, FusionCore=30)
;; so ResponseData always reports require_attached=#f for ghost/thor/battlecruiser even though SC2
;; strictly requires an attached TechLab (#5191533, #5191534).
(dynamic-wind
 void
 (lambda ()
   (define (mk-ut id nm m g sup bt treq req-att?)
     (sc2-unit-data-entry id nm #t 2 '() 2.8125 0.0 '() m g sup 0.0 0 bt '() 0 treq req-att? 11.0))
   (define live-terran-data
     (sc2-data
      '()
      (list (mk-ut 50  "Ghost"         150 125 2.0 640.0 26 #f)
            (mk-ut 51  "Marauder"      100  25 2.0 480.0 37 #t)
            (mk-ut 52  "Thor"          300 200 6.0 960.0 29 #f)
            (mk-ut 57  "Battlecruiser" 400 300 6.0 1440.0 30 #f)
            (mk-ut 692 "Cyclone"       150 100 3.0 720.0 0  #f))
      '() '() '()))
   (register-sc2-response-data! live-terran-data)
   (check-true "w69-live-ghost-requires-techlab" (sc2-unit-requires-techlab? 'ghost))
   (check-true "w69-live-thor-requires-techlab" (sc2-unit-requires-techlab? 'thor))
   (check-true "w69-live-bc-requires-techlab" (sc2-unit-requires-techlab? 'battlecruiser))
   (check-true "w69-live-marauder-requires-techlab" (sc2-unit-requires-techlab? 'marauder))
   (check-equal "w69-live-cyclone-dynamic-require-attached" (sc2-unit-requires-techlab? 'cyclone) #f)
   (check-true "w69-live-ghost-prereq-keeps-barracks-techlab"
               (and (memq 'barracks-techlab (sc2-tech-node-prereqs (lookup-sc2-tech-node 'ghost))) #t))
   (check-true "w69-live-thor-prereq-keeps-factory-techlab"
               (and (memq 'factory-techlab (sc2-tech-node-prereqs (lookup-sc2-tech-node 'thor))) #t))
   (check-true "w69-live-bc-prereq-keeps-starport-techlab"
               (and (memq 'starport-techlab (sc2-tech-node-prereqs (lookup-sc2-tech-node 'battlecruiser))) #t))
   ;; Full runtime -> fairplay -> wire 562 round-trip under SC2-LIVE-DATA-ACTIVE?=#t
   (define (run-ghost-rt tl-busy?)
     (define rt (make-live-bot-runtime #:race 'Terran))
     (define mst (rt-macro-engine-state rt))
     (when (macro-engine-state? mst)
       (set-macro-engine-state-bo-handoff-active?! mst #t))
     (define base-bldgs
       (list (hash 'id 101 'type 'orbital-command 'x 40.0 'y 40.0 'hp 1500.0 'build-progress 1.0 'order-count 1)
             (hash 'id 102 'type 'orbital-command 'x 62.0 'y 40.0 'hp 1500.0 'build-progress 1.0 'order-count 1)
             (hash 'id 103 'type 'orbital-command 'x 84.0 'y 40.0 'hp 1500.0 'build-progress 1.0 'order-count 1)
             (hash 'id 201 'type 'ghost-academy    'x 36.0 'y 36.0 'hp 1250.0 'build-progress 1.0 'order-count 0)
             (hash 'id 202 'type 'factory          'x 34.0 'y 40.0 'hp 1250.0 'build-progress 1.0 'order-count 1)
             (hash 'id 203 'type 'starport         'x 34.0 'y 44.0 'hp 1300.0 'build-progress 1.0 'order-count 1)
             (hash 'id 204 'type 'engineering-bay  'x 38.0 'y 34.0 'hp 850.0  'build-progress 1.0 'order-count 1)
             (hash 'id 205 'type 'supply-depot     'x 32.0 'y 32.0 'hp 400.0  'build-progress 1.0 'order-count 0)
             (hash 'id 555 'type 'barracks         'x 42.0 'y 42.0 'hp 1000.0 'build-progress 1.0 'add-on-tag 556 'order-count 0)
             (hash 'id 556 'type 'barracks-reactor 'x 44.5 'y 41.5 'hp 400.0  'build-progress 1.0 'order-count 0)
             (hash 'id 844 'type 'barracks         'x 46.0 'y 46.0 'hp 1000.0 'build-progress 1.0 'add-on-tag 845 'order-count 0)
             (hash 'id 845 'type 'barracks-reactor 'x 48.5 'y 45.5 'hp 400.0  'build-progress 1.0 'order-count 0)
             (hash 'id 765 'type 'barracks         'x 44.0 'y 44.0 'hp 1000.0 'build-progress 1.0 'add-on-tag 766
                   'order-count (if tl-busy? 1 0)
                   'orders (if tl-busy? (list (hash 'ability-id 563 'ability-sym 'marauder 'progress 0.5)) '()))
             (hash 'id 766 'type 'barracks-techlab 'x 46.5 'y 43.5 'hp 400.0  'build-progress 1.0 'order-count 0)))
     (define allies
       (append
        (for/list ([i (in-range 60)])
          (hash 'id (+ 1000 i) 'type 'scv 'x 40.0 'y 40.0 'hp 45.0 'build-progress 1.0))
        (for/list ([i (in-range 14)])
          (hash 'id (+ 2000 i) 'type 'marine 'x 50.0 'y 45.0 'hp 45.0 'build-progress 1.0))
        (for/list ([i (in-range 6)])
          (hash 'id (+ 2100 i) 'type 'marauder 'x 50.0 'y 46.0 'hp 125.0 'build-progress 1.0))))
     (define enemies
       (append
        (for/list ([i (in-range 4)])
          (hash 'id (+ 9000 i) 'type 'high-templar 'x 120.0 'y 120.0 'hp 40.0 'shield 40.0 'build-progress 1.0))
        (for/list ([i (in-range 4)])
          (hash 'id (+ 9100 i) 'type 'archon 'x 122.0 'y 120.0 'hp 10.0 'shield 350.0 'build-progress 1.0))))
     (define ghost-tags '())
     (for ([k (in-range 4)])
       (define fr (+ 12600 (* k 4)))
       (define res
         (step-live-bot-runtime!
          rt
          (hash 'frame fr 'race 'Terran 'enemy-race 'Protoss
                'minerals 1200 'gas 800 'supply-used 110 'supply-cap 160
                'mineral-harvesters 48 'gas-harvesters 12
                'researched-upgrades '(stimpack combat-shield concussive-shells)
                'camera-x 44.0 'camera-y 44.0
                'base-x 40.0 'base-y 40.0 'natural-x 62.0 'natural-y 40.0 'third-x 84.0 'third-y 40.0
                'enemy-x 160.0 'enemy-y 160.0
                'ally-buildings base-bldgs
                'ally-units allies
                'enemy-units enemies
                'enemy-buildings (list (hash 'id 9500 'type 'templar-archive 'x 158.0 'y 158.0 'hp 500.0 'shield 500.0 'build-progress 1.0)))))
       (define fp-res (hash-ref res 'fairplay-step-result #f))
       (define raw-acts (fairplay-step-result->sc2-raw-actions fp-res))
       (for ([a (in-list raw-acts)] #:when (sc2-raw-unit-command? a))
         (when (= (sc2-raw-unit-command-ability-id a) 562)
           (set! ghost-tags (append ghost-tags (sc2-raw-unit-command-unit-tags a))))))
     ghost-tags)
   (define busy-ghost-tags (run-ghost-rt #t))
   (define idle-ghost-tags (run-ghost-rt #f))
   (check-equal "w69-live-ghost-562-never-targets-reactor-when-tl-busy" busy-ghost-tags '())
   (check-true "w69-live-ghost-562-emits-on-techlab-barracks"
               (and (pair? idle-ghost-tags)
                    (andmap (lambda (t) (= t 765)) idle-ghost-tags))))
 (lambda ()
   (reset-sc2-live-response-data!)))

;; -----------------------------------------------------------------------------
;; 7. 100% Ground-Truth Membership & Zero-Collision Audit of All ID Tables
;; -----------------------------------------------------------------------------

(define (check-id-table-membership label ht gt-ht [allowed-legacy '()])
  (define bad
    (for/list ([(id sym) (in-hash ht)]
               #:when (and (not (memv id allowed-legacy))
                           (not (hash-has-key? gt-ht id))))
      (cons id sym)))
  (check-equal label bad '()))

(check-id-table-membership "unit-type-id-table-100pct-in-gt" SC2-UNIT-ID->SYM GT-UNIT-ID->NAME)
(check-id-table-membership "upgrade-id-table-100pct-in-gt" SC2-UPGRADE-ID->SYM GT-UPGRADE-ID->NAME)
(check-id-table-membership "buff-id-table-100pct-in-gt" SC2-BUFF-ID->SYM GT-BUFF-ID->NAME)
(check-id-table-membership "effect-id-table-100pct-in-gt" SC2-EFFECT-ID->SYM GT-EFFECT-ID->NAME)
;; All canonical outbound ability IDs in SC2-ABILITY-SYM->ID MUST exist in `data/proto/ability_id.py`!
(let ([bad-out
       (for/list ([(sym id) (in-hash SC2-ABILITY-SYM->ID)]
                  #:when (not (hash-has-key? GT-ABILITY-ID->NAME id)))
         (cons sym id))])
  (check-equal "outbound-ability-sym-to-id-100pct-in-gt" bad-out '()))

;; Check reverse-map consistency: every primary ID in `SC2-UNIT-ID->SYM`, `SC2-UPGRADE-ID->SYM`,
;; `SC2-BUFF-ID->SYM`, `SC2-EFFECT-ID->SYM` round-trips back to the exact same ID!
(for ([spec (in-list (list (list "unit" SC2-UNIT-ID->SYM SC2-UNIT-SYM->ID)
                           (list "upgrade" SC2-UPGRADE-ID->SYM SC2-UPGRADE-SYM->ID)
                           (list "buff" SC2-BUFF-ID->SYM SC2-BUFF-SYM->ID)
                           (list "effect" SC2-EFFECT-ID->SYM SC2-EFFECT-SYM->ID)))])
  (match-define (list lbl i2s s2i) spec)
  (define bad
    (for/list ([(id sym) (in-hash i2s)]
               #:when (not (equal? (hash-ref s2i sym #f) id)))
      (list id sym (hash-ref s2i sym #f))))
  (check-equal (format "~a-id-table-bijective-primary-roundtrip" lbl) bad '()))

(define elapsed-ms (- (current-inexact-milliseconds) start-ms))
(printf "[sc2-proto-full-audit-test] PASS: ~a assertions, FAIL: ~a, elapsed: ~ams\n"
        pass-count fail-count (real->decimal-string elapsed-ms 1))
(when (> fail-count 0)
  (exit 1))
