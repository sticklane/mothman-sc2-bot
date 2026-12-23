#lang racket/base

(require file/unzip
         json
         racket/file
         racket/list
         racket/runtime-path
         "../../../builds/registry.rkt"
         "../../../builds/schema.rkt")

(define-runtime-path deployment "../../../.github/workflows/deploy-aiarena.yml")
(define-runtime-path ladder "../../../ladder")
(define-runtime-path runtime "../../../lib/bot-runtime.rkt")
(define runtime-only? (equal? (current-command-line-arguments) #("--runtime")))

(define (ladder-race name)
  (define zip (build-path ladder (string-append name ".zip")))
  (define race #f)
  (unzip-entry zip (read-zip-directory zip) #"config.json"
               (lambda (_name _directory? input)
                 (set! race (hash-ref (read-json input) 'BotRace))
                 #f))
  race)
(define identities
  (regexp-match*
   #px"\"(Mothman-[ZTPX][2C]?)\", +\"(v1|v2|vc)\", +\"ladder/(Mothman-[ZTPX])\\.zip\""
   (file->string deployment)
   #:match-select cdr))

(define requested-races
  (for/hash ([name (in-list (remove-duplicates (map third identities)))])
    (values name (ladder-race name))))
(define known-races '(Zerg Terran Protoss))
(define (book-id book)
  (if book (symbol->string (cheese-build-spec-id book)) 'null))

(define (matrix rows)
  (for*/list ([identity (in-list rows)]
              [our (in-list
                    (let ([race (hash-ref requested-races (third identity))])
                      (if (equal? race "Random") known-races (list (string->symbol race)))))]
              [enemy (in-list (append known-races '(Random Unknown)))]
              [seed (in-list '(2 1 -1))])
    (define name (first identity))
    (define requested (hash-ref requested-races (third identity)))
    (define cheese? (equal? (second identity) "vc"))
    (define random? (equal? requested "Random"))
    (hasheq 'name name 'edition (second identity) 'requested requested
            'own (symbol->string our) 'opponent (symbol->string enemy) 'seed seed
            'started_random random? 'cheese cheese?
            'book (if cheese?
                      (book-id
                       (select-cheese-build-spec our enemy 'auto seed
                                                 #:started-as-random? random?))
                      'null))))

(define input-examples
  '(("opponent-id" "TorchesAIE" 34.0 32.0 29000000)
    ("βeta" "地图" 31.5 32.5 100)
    ("" "" #f #f -1)
    ("opponent" "map" 158.5 157.5 999)))

(define (seed-case inputs)
  (define derive-vc-auto-match-seed (dynamic-require runtime 'derive-vc-auto-match-seed))
  (define opponent (first inputs))
  (define map (second inputs))
  (define x (third inputs))
  (define y (fourth inputs))
  (define minute (fifth inputs))
  (define obs (hasheq 'opponent-id opponent 'map-name map 'match-seed-minute minute))
  (define positioned (if x (hash-set (hash-set obs 'base-x x) 'base-y y) obs))
  (hasheq 'opponent opponent 'map map 'home (if x (list x y) 'null) 'minute minute
          'seed (derive-vc-auto-match-seed positioned)))

(define town-halls (hasheq 'Zerg 'hatchery 'Terran 'command-center 'Protoss 'nexus))
(define workers (hasheq 'Zerg 'drone 'Terran 'scv 'Protoss 'probe))
(define mineral-patches
  (for/list ([i (in-range 8)])
    (hash 'id (+ 100 i) 'type 'mineral-field 'x (+ 25.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))

(define (run-trace own profile seed frames #:declared? [declared? #f])
  (define make-live-bot-runtime (dynamic-require runtime 'make-live-bot-runtime))
  (define step-live-bot-runtime! (dynamic-require runtime 'step-live-bot-runtime!))
  (define rt-cheese-active-spec (dynamic-require runtime 'rt-cheese-active-spec))
  (define rt-cheese-state (dynamic-require runtime 'rt-cheese-state))
  (define rt (make-live-bot-runtime #:race own #:cheese-mode? #t #:cheese-profile profile
                                   #:cheese-seed seed #:started-as-random? #t))
  (define output-frames
    (for/list ([frame (in-list frames)])
      (define tick (first frame))
      (define enemy (second frame))
      (define minute (third frame))
      (void (step-live-bot-runtime!
             rt
             (hash 'frame tick 'race own 'enemy-race (if declared? 'Random enemy)
                   'opponent-requested-race (if declared? enemy 'Random) 'match-seed-minute minute
                   'opponent-id "opponent" 'map-name "map"
                   'minerals 100 'gas 0 'supply-used 16 'supply-cap 23
                   'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0
                   'enemy-x 152.0 'enemy-y 152.0
                   'ally-buildings
                   (list (hash 'id 200 'type (hash-ref town-halls own) 'x 32.0 'y 32.0
                               'hp 1500 'max-hp 1500 'build-progress 1.0))
                   'ally-units
                   (for/list ([i (in-range 16)])
                     (hash 'id (+ 300 i) 'type (hash-ref workers own) 'x (+ 29.0 (* 0.2 i))
                           'y 32.0 'hp 40 'max-hp 40))
                   'enemy-buildings '() 'enemy-units '() 'mineral-patches mineral-patches)))
      (hasheq 'tick tick 'opponent (symbol->string enemy) 'minute minute
              'book (book-id (rt-cheese-active-spec rt))
              'race_reveal_fallback (eq? (hash-ref (rt-cheese-state rt) 'fallback-reason #f)
                                        'race-reveal))))
  (hasheq 'own (symbol->string own) 'profile profile 'seed seed
          'declared declared? 'frames output-frames))

(define catalog
  (for/list ([playbook (in-list CHEESE-PLAYBOOKS)])
    (define spec (playbook->legacy-cheese-build-spec playbook))
    (hasheq 'id (symbol->string (cheese-build-spec-id spec))
            'race (symbol->string (cheese-build-spec-race spec))
            'matchup (symbol->string (cheese-build-spec-matchup spec)))))

(write-json
 (if runtime-only?
     (hasheq 'seeds (map seed-case input-examples)
         'traces
         (list (run-trace 'Protoss "auto" 0 '((400 Random 100) (1100 Zerg 101)))
               (run-trace 'Protoss "auto" 0 '((400 Random 100) (1100 Terran 101) (1110 Terran 102)))
               (run-trace 'Terran "auto" 0 '((0 Terran 100) (448 Protoss 101)))
               (run-trace 'Terran "auto" 0 '((0 Terran 100) (1008 Protoss 101)))
               (run-trace 'Zerg "unknown-profile" 0 '((400 Protoss 100) (500 Zerg 101)))
               (run-trace 'Terran "auto" 0 '((0 Terran 100) (448 Protoss 101)) #:declared? #t)
               (run-trace 'Terran "auto" 0 '((0 Terran 100) (1008 Protoss 101)) #:declared? #t)
               (run-trace 'Zerg "  ZVP-12POOL-LING-FLOOD  " 1
                          '((400 Random 100) (1100 Protoss 101)))
               (run-trace 'Zerg "unknown-profile" 0 '((400 Protoss 100) (500 Zerg 101))
                          #:declared? #t)))
     (hasheq 'matrix (matrix identities) 'catalog catalog)))
(newline)
