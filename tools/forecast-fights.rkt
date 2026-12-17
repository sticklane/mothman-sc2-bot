#lang racket/base
;; One JSON object per line. Forecast from p1's perspective. Preserve unit
;; order for downstream joins even when structures get their own sim input.
(require json racket/list racket/math
         "../lib/tactics/combat-sim.rkt"
         "../lib/tactics/tactics-types.rkt"
         (only-in "../lib/sc2-game-constants.rkt"
                  canonical-unit-type-sym SC2-UNIT-COMBAT-STATS-TABLE SC2-ALL-STRUCTURE-SYMS))

;; Names in sc2-tactics-arena.py. Distinguish recognized research from
;; effects that combat-sim actually takes into account.
(define modeled
  '(chitinous-plating metabolic-boost glial-reconstitution muscular-augments
    charge stimpack grooved-spines anion-pulse-crystals hi-sec-auto-tracking
    seismic-spines advanced-ballistics protoss-ground-weapons-1
    protoss-ground-weapons-2 protoss-ground-weapons-3))
(define other
  '(burrow tunneling-claws adrenal-glands centrifugal-hooks adaptive-talons
    hydralisk-frenzy anabolic-synthesis neural-parasite overlord-speed
    warpgate blink resonating-glaives extended-thermal-lance gravitic-drive
    gravitic-booster flux-vanes tectonic-destabilizers psi-storm shadow-strike
    combat-shield concussive-shells drilling-claws smart-servos infernal-preigniter
    cyclone-lock-on-damage banshee-cloak interference-matrix hyperflight-rotors
    personal-cloaking weapon-refit))
(define (key name) (regexp-replace* #px"[-_ ]" (string-downcase name) ""))
(define upgrades
  (for/fold ([table (hash "stim" '(stimpack) "lurkerrange" '(seismic-spines)
                          "thermallance" '(extended-thermal-lance)
                          "graviticboosters" '(gravitic-booster)
                          "tempestgroundattackupgrade" '(tectonic-destabilizers)
                          "shadowstride" '(shadow-strike)
                          "cloak" '(banshee-cloak personal-cloaking))])
            ([sym (in-list (append modeled other))])
    (hash-set table (key (symbol->string sym)) (list sym))))
(define (research names)
  (remove-duplicates
   (append-map (lambda (name)
                 (hash-ref upgrades (key name)
                           (lambda () (error 'forecast "unknown upgrade ~s" name))))
               names)))

(define (unit raw)
  (define name (hash-ref raw 'type))
  (define canonical (canonical-unit-type-sym name))
  (define sym
    (case canonical
      [(swarm-host-mp) 'swarm-host]
      [(swarm-host-mp-burrowed) 'swarm-host-burrowed]
      [(locust-mp) 'locust]
      [(locust-mp-flying) 'locust-flying]
      [else canonical]))
  ;; The simulator has a generic fallback profile. Never use it for scoring.
  (unless (and (string? name) (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE sym)
               ;; These are skipped or collapsed to another form by combat-sim.
               (not (memq sym '(interceptor mule transport-overlord-cocoon
                                drone-burrowed baneling-burrowed ultralisk-burrowed
                                hydralisk-burrowed queen-burrowed ravager-burrowed
                                zergling-burrowed overlord-transport))))
    (error 'forecast "unsupported unit ~s" name))
  (define prof (lookup-sim-unit-profile sym))
  (define flying (hash-ref raw 'flying (sim-unit-profile-flying? prof)))
  (unless (and (boolean? flying) (exact-nonnegative-integer? (hash-ref raw 'id)))
    (error 'forecast "invalid flying or id for ~s" name))
  ;; Sim buckets derive flight from mode, so reject conflicting records.
  (unless (eq? flying (sim-unit-profile-flying? prof))
    (error 'forecast "flying contradicts profile for ~s" name))
  (for ([k '(x y hp max-hp shield max-shield energy)])
    (define v (hash-ref raw k (lambda () (if (memq k '(x y)) #f 1))))
    (unless (and (rational? v) (not (infinite? (exact->inexact v)))
                 (or (memq k '(x y)) (if (memq k '(hp max-hp)) (positive? v) (>= v 0))))
      (error 'forecast "invalid ~a for ~s" k name)))
  (define mh (hash-ref raw 'max-hp (sim-unit-profile-max-hp prof)))
  (define ms (hash-ref raw 'max-shield (sim-unit-profile-max-shield prof)))
  (define u (hasheq 'type sym 'id (hash-ref raw 'id)
                    'x (hash-ref raw 'x) 'y (hash-ref raw 'y)
                    'hp (hash-ref raw 'hp mh) 'max-hp mh
                    'shield (hash-ref raw 'shield ms) 'max-shield ms
                    'flying? flying 'flying flying))
  (if (hash-has-key? raw 'energy) (hash-set u 'energy (hash-ref raw 'energy)) u))

(define (side rows)
  (unless (pair? rows) (error 'forecast "empty side"))
  (define all (map unit rows))
  (define-values (buildings units)
    (partition (lambda (u) (memq (hash-ref u 'type) SC2-ALL-STRUCTURE-SYMS)) all))
  (values units buildings
          (for/list ([u all]) (sim-unit-profile-value (lookup-sim-unit-profile (hash-ref u 'type))))))

(define (forecast row)
  (define-values (a ab av) (side (hash-ref row 'p1)))
  (define-values (e eb ev) (side (hash-ref row 'p2)))
  (when (null? a) (error 'forecast "p1 needs mobile units"))
  (define au (research (hash-ref row 'p1_upgrades '())))
  (define eu (research (hash-ref row 'p2_upgrades '())))
  (define v (simulate-squad-engagement a e #:ally-buildings ab #:enemy-buildings eb
                                       #:ally-upgrades au #:enemy-upgrades eu
                                       #:include-ally-workers? #t))
  (hasheq 'commit (sim-verdict-commit-net-delta v)
          'retreat (sim-verdict-retreat-net-delta v)
          'action (symbol->string (sim-verdict-recommended-action v))
          'ratio (sim-verdict-trade-ratio v)
          'p1_values av 'p2_values ev
          'p1_upgrades (map symbol->string au) 'p2_upgrades (map symbol->string eu)
          'unmodeled_upgrades (for/list ([s (remove-duplicates (append au eu))]
                                         #:when (memq s other)) (symbol->string s))))

(define (process line)
  (with-handlers ([exn:fail? (lambda (e) (jsexpr->string (hasheq 'error (exn-message e))))])
    (define in (open-input-string line))
    (define row (read-json in))
    (unless (eof-object? (read-json in)) (error 'forecast "multiple objects"))
    (jsexpr->string (forecast row))))
(module+ main
  (for ([line (in-lines)]) (displayln (process line)) (flush-output)))

(module+ test
  (require rackunit)
  (define (at id type x) (hasheq 'id id 'type type 'x x 'y 40))
  (define m (at 1 "marine" 40))
  (define v (at 2 "viking-fighter" 41))
  (define c (at 3 "photon-cannon" 42))
  (define e (at 4 "zealot" 44))
  (define row (hasheq 'p1 (list m c v) 'p2 (list e)
                      'p1_upgrades '("Stim" "CombatShield")
                      'p2_upgrades '("ProtossGroundWeapons2")))
  (define result (string->jsexpr (process (jsexpr->string row))))
  (check-equal? (hash-ref result 'p1_values)
                (map (lambda (s) (sim-unit-profile-value (lookup-sim-unit-profile s)))
                     '(marine photon-cannon viking)))
  (check-equal? (hash-ref result 'p1_upgrades) '("stimpack" "combat-shield"))
  (check-equal? (hash-ref result 'unmodeled_upgrades) '("combat-shield"))
  (check-equal? (research '("LurkerRange" "Cloak"))
                '(seismic-spines banshee-cloak personal-cloaking))
  (define-values (mobile structures values-in-order) (side (list m c v)))
  (check-equal? (map (lambda (u) (hash-ref u 'type)) mobile) '(marine viking))
  (check-equal? (map (lambda (u) (hash-ref u 'type)) structures) '(photon-cannon))
  (check-equal? (hash-ref (unit (hash-set m 'energy 0)) 'energy) 0)
  (check-false (hash-has-key? (unit m) 'energy))
  (check-equal? (hash-ref (unit v) 'flying) #t)
  (check-equal? (hash-ref (unit m) 'hp) 45.0)
  (check-equal? (hash-ref (unit (hash-set e 'shield 0)) 'shield) 0)
  (check-equal? (hash-ref (unit (at 5 "lurker-mp-burrowed" 40)) 'type) 'lurker-burrowed)
  (check-exn #rx"unknown upgrade" (lambda () (research '("NoSuchUpgrade"))))
  (check-exn #rx"unsupported unit" (lambda () (unit (at 6 "ghostship" 40))))
  (check-exn #rx"unsupported unit" (lambda () (unit (at 6 "baneling-burrowed" 40))))
  (check-exn #rx"contradicts" (lambda () (unit (hash-set m 'flying #t))))
  (check-true (hash-has-key? (string->jsexpr (process "{")) 'error))
  (check-true (number? (hash-ref (string->jsexpr (process (jsexpr->string row))) 'commit))))
