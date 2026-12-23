#lang racket/base

;; Run from the repository root. Pass a raw SC2 ResponseData protobuf to
;; refresh the deployed catalog's aliases and patch-specific research IDs.
;; A Response wrapper or its nested ResponseData payload is accepted.
;; The checked-in catalog uses the shroud-1741/data/data.pb game capture.
;; racket crates/mothman/tools/export-symbols.rkt DATA.pb > crates/mothman/src/books/symbols.json
(require json
         racket/cmdline
         racket/file
         racket/list
         racket/match
         racket/runtime-path
         racket/string
         "../../../lib/sc2-protobuf-ws.rkt")

(define-runtime-path books-path "../src/books.json")
(define data-path
  (command-line #:program "export-symbols" #:args ([data-path #f]) data-path))
;; A campaign or vanity record can reuse a ladder unit name. Keep the
;; actuator's stable symbol when the live catalog introduces that collision.
(define stable-kinds (hash-copy SC2-UNIT-SYM->ID))
(define live-data
  (and data-path
       (let* ([bytes (file->bytes data-path)]
              [fields (decode-protobuf-message bytes)]
              [payload (match (assv 13 fields)
                         [(list 13 2 body) body]
                         [_ bytes])]
              [data (decode-response-data-bytes payload)])
         (unless (and (pair? (sc2-data-units data)) (pair? (sc2-data-upgrades data)))
           (error 'export-symbols "expected an SC2 ResponseData payload"))
         (register-sc2-response-data! data)
         data)))
(for ([(name id) (in-hash stable-kinds)])
  (hash-set! SC2-UNIT-SYM->ID name id))
(define live-orders
  (and live-data
       (for/hasheqv ([ability (in-list (sc2-data-abilities live-data))]
                     #:when (sc2-ability-data-entry-available? ability))
         (values (sc2-data-entry-id ability) #t))))

(define books (call-with-input-file books-path read-json))
(define steps
  (append-map (lambda (book) (hash-ref book 'steps))
              (append (hash-ref books 'books) (hash-ref books 'followups))))

(define units (hash-copy SC2-UNIT-ID->SYM))
(define upgrades (hash-copy SC2-UPGRADE-ID->SYM))
(define abilities (hash-copy SC2-ABILITY-ID->SYM))
(define commands (hash-copy SC2-ABILITY-SYM->ID))
(define order-kinds (make-hasheqv))

(define (strip-production-prefix sym)
  (define name (symbol->string sym))
  (for/or ([prefix (in-list '("warp-in-" "train-" "build-" "morph-" "research-"))])
    (and (string-prefix? name prefix)
         (string->symbol (substring name (string-length prefix))))))

;; Prefer target spellings from the book where the wire uses an alias.
(for ([step (in-list steps)])
  (define target (string->symbol (hash-ref step 'target_sym)))
  (define kind (hash-ref step 'kind))
  (define research? (equal? kind "research"))
  (define id ((if research? upgrade-symbol->sc2-id unit-symbol->sc2-id) target #f))
  (define issue
    ((match kind
       ["research" research-symbol->ability-id]
       ["train" train-symbol->ability-id]
       ["morph" morph-symbol->ability-id]
       [(or "build" "expand" "addon") build-symbol->ability-id])
     target))
  (unless (and id issue)
    (error 'export-symbols "unmapped ~a step for ~a" kind target))
  (when (and live-orders (not (hash-has-key? live-orders issue)))
    (error 'export-symbols "catalog has no available ability ~a for ~a step ~a" issue kind target))
  (hash-set! (if research? upgrades units) id target)
  (hash-set! commands target issue))

(define (target-for sym)
  (define target (strip-production-prefix sym))
  (and target
       (let* ([research? (string-prefix? (symbol->string sym) "research-")]
              [id ((if research? upgrade-symbol->sc2-id unit-symbol->sc2-id) target #f)])
         (if id (hash-ref (if research? upgrades units) id) target))))

;; Keep production, warp-in and mode-change observations distinct where they
;; yield different units. Generic add-ons retain their generic target.
(for ([(id sym) (in-hash SC2-ABILITY-ID->SYM)])
  (define target (target-for sym))
  (when target
    (define name (symbol->string sym))
    (define kind
      (cond [(or (string-prefix? name "warp-in-") (string-prefix? name "train-")) "train"]
            [(string-prefix? name "morph-") "morph"]
            [(string-prefix? name "research-") "research"]
            [(or (string-suffix? name "reactor") (string-suffix? name "tech-lab")
                 (string-suffix? name "techlab")) "addon"]
            [else "build"]))
    (hash-set! abilities id target)
    (hash-set! order-kinds id kind)))

;; Prefer canonical issuing abilities for every alias and retain explicit
;; wire command names such as warp-in-stalker for callers that need them.
(for ([table (in-list (list SC2-UNIT-SYM->ID SC2-UPGRADE-SYM->ID))]
      [resolver (in-list
                 (list (lambda (sym)
                         (or (train-symbol->ability-id sym)
                             (build-symbol->ability-id sym)
                             (morph-symbol->ability-id sym)))
                       research-symbol->ability-id))])
  (for ([sym (in-hash-keys table)])
    (define id (resolver sym))
    (when id (hash-ref! commands sym (lambda () id)))))

(for ([step (in-list steps)])
  (define target (string->symbol (hash-ref step 'target_sym)))
  (define id (hash-ref commands target))
  (define kind (hash-ref step 'kind))
  (hash-set! abilities id target)
  (hash-set! order-kinds id (if (equal? kind "expand") "build" kind)))

(define (rows table)
  (for/list ([key (in-list
                   (if (andmap number? (hash-keys table))
                       (sort (hash-keys table) <)
                       (sort (hash-keys table) symbol<?)))])
    (define (stringify value)
      (if (symbol? value) (symbol->string value) value))
    (list (stringify key) (stringify (hash-ref table key)))))

(displayln "{")
(for ([name (in-list '(units abilities upgrades kinds commands research order_kinds))]
      [table (in-list (list units abilities upgrades SC2-UNIT-SYM->ID commands SC2-UPGRADE-SYM->ID order-kinds))]
      [index (in-naturals)])
  (printf "  \"~a\": [\n" name)
  (display "    ")
  (display (string-join (map jsexpr->string (rows table)) ",\n    "))
  (printf "\n  ]~a\n" (if (= index 6) "" ",")))
(displayln "}")
