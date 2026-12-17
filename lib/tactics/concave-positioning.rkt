#lang racket/base

;; =============================================================================
;; `lib/tactics/concave-positioning.rkt`
;; Generalizable Combat Concave, Front-to-Back Layering, Caster Rear Leash,
;; Zerg Two-Wing Surround & Uphill-Siege Ramp Brake
;;
;; All calculations are pure, lightweight (`O(N log N)` flonum math, `< 0.2ms/step`),
;; race-general, and map-symmetry-agnostic. Units already inside immediate weapon
;; firing range (`<= weapon-range + 1.0t`) are NEVER pulled off DPS.
;; =============================================================================

(require racket/flonum
         racket/list
         racket/math
         racket/set
         (only-in "../perception/frame-perception.rkt"
                  fp-entry?
                  fp-entry-unit)
         (only-in "../sc2-game-constants.rkt"
                  SC2-SECONDS->FRAMES
                  sc2-canonical-unit-sym
                  sc2-supply-cost))

(provide
 (struct-out combat-pos-ctx)
 compute-active-mining-spine-anchor
 STAGE-SPINE-ACTIVE-HARVESTERS
 build-combat-positioning-context
 compute-local-cluster-axis
 compute-front-to-back-advance-pt
 compute-caster-rear-leash-pt
 compute-zerg-surround-wing-pt
 compute-ling-bane-two-corridor-flank-pt
 compute-pre-contact-splash-arc-pt
 plan-fractional-siege-leapfrog
 zerg-uphill-ramp-hold-pt
 all-race-uphill-ramp-hold-pt
 compute-highground-tank-hold-pt
 compute-lateral-concave-spread-pt
 compute-in-combat-concave-step-pt
 compute-defensive-pre-arc-pt
 compute-defensive-pre-arc-wing-sum
 compute-blind-uphill-retreat-pt
 plan-high-ground-vision-actions
 partition-commit-concave-wings)

;; =============================================================================
;; Classification Tables
;; =============================================================================

(define PROTOSS-FRONT-SYMS '(zealot archon))
(define PROTOSS-MID-SYMS   '(stalker adept))
(define PROTOSS-HEAVY-BACK-SYMS '(immortal colossus sentry high-templar tempest carrier))
(define PROTOSS-CORE-SYMS  '(zealot archon stalker adept immortal))
(define PROTOSS-CASTER-SYMS '(high-templar sentry disruptor colossus tempest carrier))
(define FRIENDLY-MELEE-ENGAGE-SYMS '(zealot archon zergling ultralisk hellbat dark-templar baneling))

(define TERRAN-FRONT-SYMS  '(marauder hellbat))
(define TERRAN-MID-SYMS    '(marine))
(define TERRAN-BIO-SYMS    '(marine marauder hellbat ghost reaper))
(define TERRAN-CASTER-SYMS '(medivac raven ghost siege-tank liberator))

(define ZERG-FRONT-SYMS         '(zergling baneling roach ultralisk))
(define ZERG-DURABLE-FRONT-SYMS '(roach ultralisk baneling))
;; Fast melee two-wing surround symbols (never pull ranged `roach`/`ravager`/`hydralisk` laterally into choke walls!)
(define ZERG-SURROUND-SYMS '(zergling zealot))
(define ZERG-MID-SYMS      '(hydralisk ravager))
(define ZERG-CORE-SYMS     '(zergling baneling roach ravager hydralisk ultralisk))
(define ZERG-CASTER-SYMS   '(infestor viper lurker lurker-mp brood-lord broodlord))
(define ZERG-GROUND-HOLD-SYMS '(zergling baneling roach hydralisk ultralisk))
(define ZERG-UPHILL-BREAKER-SYMS '(ravager viper brood-lord broodlord mutalisk corruptor swarm-host swarm-host-mp))

(define ALL-RACE-GROUND-HOLD-SYMS
  '(zergling baneling roach hydralisk ultralisk
    marine marauder hellion hellbat cyclone ghost reaper
    zealot stalker adept sentry immortal archon dark-templar high-templar))

(define ALL-RACE-UPHILL-BREAKER-SYMS
  '(ravager viper brood-lord broodlord mutalisk corruptor swarm-host swarm-host-mp
    siege-tank siege-tank-sieged liberator liberator-ag battlecruiser banshee viking-fighter raven
    colossus tempest disruptor warp-prism void-ray voidray carrier phoenix oracle))

(define RANGED-CONCAVE-SYMS
  '(marine marauder siege-tank ghost stalker adept immortal colossus sentry
    hydralisk roach ravager))

(define ENEMY-SPLASH-SYMS
  '(siege-tank-sieged baneling colossus high-templar
    disruptor disruptor-phased
    lurker-burrowed lurker-mp-burrowed
    widow-mine-burrowed archon))

(define ENEMY-UPHILL-SIEGE-SYMS
  '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed))

(define ENEMY-AIR-COMBAT-ATTACKER-SYMS
  '(mutalisk banshee oracle void-ray voidray liberator liberator-ag
    battlecruiser carrier tempest mothership brood-lord broodlord phoenix))

(define NON-COMBAT-IGNORE-SYMS
  '(larva egg changeling overlord overlord-cocoon observer observer-siege-mode
    overseer overseer-siege-mode creep-tumor creep-tumor-burrowed))

;; =============================================================================
;; Context Structure
;; =============================================================================

(struct combat-pos-ctx
  (enemy-cnt
   enemy-cx
   enemy-cy
   fwd-ux          ;; unit vector from ally-army -> enemy centroid
   fwd-uy
   perp-ux         ;; unit perpendicular (-fwd-uy, fwd-ux)
   perp-uy
   ;; Frontline centroids per race family
   p-front-cnt p-front-cx p-front-cy p-front-proj
   t-front-cnt t-front-cx t-front-cy t-front-proj
   z-front-cnt z-front-cx z-front-cy z-front-proj
   ;; Terran Bio + Protoss/Zerg combat core centroids for all-race caster rear leash
   t-bio-cnt t-bio-cx t-bio-cy
   p-core-cnt p-core-cx p-core-cy
   z-core-cnt z-core-cx z-core-cy
   ;; Splash, air & entrenched uphill siege records
   enemy-air-pts          ;; list of (cons ex ey) flying combat attackers (excl. support air)
   enemy-splash-pts       ;; list of (cons ex ey)
   enemy-uphill-siege     ;; list of (vector ex ey ez sym)
   ally-has-uphill-breaker?
   ally-strength-ratio
   ;; Precomputed deterministic lateral slots (uid -> (cons idx total))
   ranged-slot-ht
   zerg-surround-slot-ht
   ;; Map bounds
   map-w
   map-h)
  #:transparent)

;; ABI-preserving 2-generation non-ephemeron side-table storing per-cluster enemy
;; vectors, per-cluster axes, all-enemy elevation records, and all-race uphill-breaker
;; status without changing `combat-pos-ctx` struct arity or allocating GC ephemerons.
(define pos-ctx-extra-curr (make-hasheq))
(define pos-ctx-extra-prev (make-hasheq))

(define (pos-ctx-extra-put! ctx val)
  (when (>= (hash-count pos-ctx-extra-curr) 128) ; governor-param: 128-context generation window avoids Chez ephemeron GC scans
    (set! pos-ctx-extra-prev pos-ctx-extra-curr)
    (set! pos-ctx-extra-curr (make-hasheq)))
  (hash-set! pos-ctx-extra-curr ctx val))

(define (pos-ctx-extra pos-ctx)
  (and (combat-pos-ctx? pos-ctx)
       (or (hash-ref pos-ctx-extra-curr pos-ctx #f)
           (hash-ref pos-ctx-extra-prev pos-ctx #f))))

;; =============================================================================
;; Fast Math & Record Helpers
;; =============================================================================

(define (fl->safe v fallback)
  (if (and (real? v) (not (nan? v)) (not (infinite? v)))
      (exact->inexact v)
      (exact->inexact fallback)))

(define (dist2d-fl x1 y1 x2 y2)
  (let ([dx (fl- x1 x2)]
        [dy (fl- y1 y2)])
    (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))

(define (clamp-fl v lo hi)
  (flmax lo (flmin hi v)))

(define (rec-id u)
  (if (hash? u)
      (let ([v (hash-ref u 'id -1)])
        (if (exact-integer? v) v -1))
      -1))

(define (rec-raw-sym u)
  (cond
    [(hash? u)
     (define raw (hash-ref u 'type 'unknown))
     (cond
       [(symbol? raw) raw]
       [(string? raw) (string->symbol (string-downcase raw))]
       [else 'unknown])]
    [(symbol? u) u]
    [else 'unknown]))

(define (rec-canon-sym u)
  (sc2-canonical-unit-sym (rec-raw-sym u)))

(define (rec-xy? u)
  (and (hash? u)
       (real? (hash-ref u 'x #f))
       (real? (hash-ref u 'y #f))))

(define (rec-snapshot? u)
  (and (hash? u)
       (or (eq? (hash-ref u 'snapshot? #f) #t)
           (not (eqv? (hash-ref u 'display-type 1) 1)))))

(define (rec-x u fallback)
  (if (hash? u) (fl->safe (hash-ref u 'x fallback) fallback) (exact->inexact fallback)))

(define (rec-y u fallback)
  (if (hash? u) (fl->safe (hash-ref u 'y fallback) fallback) (exact->inexact fallback)))

(define (rec-z u)
  (if (hash? u)
      (let ([z (hash-ref u 'z (hash-ref u 'pos-z #f))])
        (if (and (real? z) (not (nan? z)) (not (infinite? z)))
            (exact->inexact z)
            #f))
      #f))

(define (rec-supply-weight u)
  (define sym (rec-canon-sym u))
  (cond
    [(memq sym NON-COMBAT-IGNORE-SYMS) 0.0]
    [(memq sym '(scv probe drone mule)) 0.3]
    [else (exact->inexact (max 1 (sc2-supply-cost sym 1)))]))

(define (build-lateral-slot-table items ecx ecy perp-ux perp-uy)
  (define ht (make-hasheqv))
  (define n (length items))
  (when (> n 0)
    (define scored
      (sort
       (for/list ([u (in-list items)])
         (define uid (rec-id u))
         (define ux (rec-x u ecx))
         (define uy (rec-y u ecy))
         (define lat (fl+ (fl* (fl- ux ecx) perp-ux)
                          (fl* (fl- uy ecy) perp-uy)))
         (cons uid lat))
       (lambda (a b)
         (or (fl< (cdr a) (cdr b))
             (and (fl= (cdr a) (cdr b)) (< (car a) (car b)))))))
    (for ([p (in-list scored)]
          [i (in-naturals)])
      (hash-set! ht (car p) (cons i n))))
  ht)

;; =============================================================================
;; Active-Mining-Weighted Defense Spine Anchor
;; =============================================================================

(define STAGE-SPINE-PATCH-RADIUS 12.0)       ; physics: 12.0t mineral line radius around Town Hall
(define STAGE-SPINE-ACTIVE-MINERALS 600.0)   ; physics: >= 600M active mineral reserve at outer base
(define STAGE-SPINE-DEPLETED-MINERALS 150.0) ; physics: < 150M depleted home mineral threshold
(define STAGE-SPINE-ACTIVE-HARVESTERS 6)     ; physics: >= 6 assigned/ideal harvesters active mining floor
(define STAGE-SPINE-DEPLETED-HARVESTERS 2)   ; physics: <= 2 harvesters depleted home base ceiling
(define STAGE-SPINE-FORWARD-BUFFER 6.5)      ; physics: 6.5t forward siege/concave buffer in front of live outer base

(define (spine-rec-complete? r)
  (or (not (hash? r))
      (fl>= (fl->safe (hash-ref r 'build-progress 1.0) 1.0) 0.999))) ; physics: completed structure build-progress threshold

(define (patch-mineral-contents mp)
  (if (not (hash? mp))
      0.0
      (let ([v (or (hash-ref mp 'mineral-contents #f)
                   (hash-ref mp 'contents #f)
                   (hash-ref mp 'minerals #f)
                   0)])
        (flmax 0.0 (fl->safe v 0.0)))))

(define (patch-list-has-mineral-data? mineral-patches)
  (and (list? mineral-patches)
       (pair? mineral-patches)
       (ormap (lambda (mp)
                (and (hash? mp)
                     (or (hash-has-key? mp 'mineral-contents)
                         (hash-has-key? mp 'contents)
                         (hash-has-key? mp 'minerals))))
              mineral-patches)))

(define (unwrap-spine-th r)
  (if (fp-entry? r) (fp-entry-unit r) r))

(define (th-harvester-count raw-th)
  (define th (unwrap-spine-th raw-th))
  (cond
    [(not (hash? th)) #f]
    [(hash-has-key? th 'assigned-harvesters)
     (flmax 0.0 (fl->safe (hash-ref th 'assigned-harvesters 0) 0.0))]
    [(hash-has-key? th 'assigned_harvesters)
     (flmax 0.0 (fl->safe (hash-ref th 'assigned_harvesters 0) 0.0))]
    [(hash-has-key? th 'ideal-harvesters)
     (flmax 0.0 (fl->safe (hash-ref th 'ideal-harvesters 0) 0.0))]
    [(hash-has-key? th 'ideal_harvesters)
     (flmax 0.0 (fl->safe (hash-ref th 'ideal_harvesters 0) 0.0))]
    [else #f]))

(define (compute-active-mining-spine-anchor
         ally-ths enemy-x enemy-y
         #:mineral-patches [mineral-patches '()]
         #:explicit-anchor [explicit-anchor #f]
         #:fallback-pt [fallback-pt #f]
         #:home-x [home-x #f]
         #:home-y [home-y #f])
  (define norm-fb
    (and (pair? fallback-pt)
         (real? (car fallback-pt))
         (real? (cdr fallback-pt))
         (cons (exact->inexact (car fallback-pt))
               (exact->inexact (cdr fallback-pt)))))
  (cond
    [(and (pair? explicit-anchor)
          (real? (car explicit-anchor))
          (real? (cdr explicit-anchor)))
     (cons (exact->inexact (car explicit-anchor))
           (exact->inexact (cdr explicit-anchor)))]
    [else
     (define fex (fl->safe enemy-x 160.5)) ; physics: default diagonal opposite X
     (define fey (fl->safe enemy-y 160.5)) ; physics: default diagonal opposite Y
     (define valid-ths
       (for/fold ([acc '()] #:result (reverse acc))
                 ([raw-th (in-list (if (list? ally-ths) ally-ths '()))])
         (define th (unwrap-spine-th raw-th))
         (if (and (rec-xy? th) (not (rec-snapshot? th)) (spine-rec-complete? th))
             (cons th acc)
             acc)))
     ;; Resolve home-xy (explicit when provided, else owned TownHall furthest from enemy-xy)
     (define-values (hx hy)
       (cond
         [(and (real? home-x) (real? home-y))
          (values (exact->inexact home-x) (exact->inexact home-y))]
         [(pair? valid-ths)
          (define best-home
            (for/fold ([bh (car valid-ths)]
                       [bd (dist2d-fl (rec-x (car valid-ths) 0.0) (rec-y (car valid-ths) 0.0) fex fey)]
                       #:result bh)
                      ([th (in-list (cdr valid-ths))])
              (define d (dist2d-fl (rec-x th 0.0) (rec-y th 0.0) fex fey))
              (if (fl> d bd) (values th d) (values bh bd))))
          (values (rec-x best-home 32.5) (rec-y best-home 32.5))] ; physics: default home base fallback
         [else
          (values 32.5 32.5)])) ; physics: default home base fallback
     ;; Safe fallback selects owned active TownHall closest to home-xy (NEVER closest to enemy!)
     (define safe-home-fb
       (or norm-fb
           (and (pair? valid-ths)
                (let* ([active-cands
                        (filter (lambda (th)
                                  (define harv (th-harvester-count th))
                                  (define rmin (and (hash-has-key? th 'remaining-minerals)
                                                    (fl->safe (hash-ref th 'remaining-minerals 0.0) 0.0)))
                                  (or (and harv (fl> harv (exact->inexact STAGE-SPINE-DEPLETED-HARVESTERS)))
                                      (and rmin (fl>= rmin STAGE-SPINE-DEPLETED-MINERALS))))
                                valid-ths)]
                       [pool (if (pair? active-cands) active-cands valid-ths)]
                       [best-th
                        (for/fold ([bt (car pool)]
                                   [bd (dist2d-fl (rec-x (car pool) 0.0) (rec-y (car pool) 0.0) hx hy)]
                                   #:result bt)
                                  ([th (in-list (cdr pool))])
                          (define d (dist2d-fl (rec-x th 0.0) (rec-y th 0.0) hx hy))
                          (if (fl< d bd) (values th d) (values bt bd)))])
                  (cons (rec-x best-th hx) (rec-y best-th hy))))))
     (cond
       [(< (length valid-ths) 3) ; physics: >= 3 bases required to shift defense spine forward from home pair
        safe-home-fb]
       [else
        (define use-patches? (patch-list-has-mineral-data? mineral-patches))
        (define any-harv-meta?
          (and (not use-patches?)
               (ormap (lambda (th)
                        (or (number? (th-harvester-count th))
                            (and (hash? th) (hash-has-key? th 'remaining-minerals))))
                      valid-ths)))
        (cond
          [(and (not use-patches?) (not any-harv-meta?))
           safe-home-fb]
          [else
           (define scored-ths
             (for/list ([th (in-list valid-ths)])
               (define thx (rec-x th 0.0))
               (define thy (rec-y th 0.0))
               (define d-home (dist2d-fl thx thy hx hy))
               (define rem-min
                 (cond
                   [use-patches?
                    (for/fold ([s 0.0]) ([mp (in-list mineral-patches)])
                      (if (and (rec-xy? mp)
                               (fl<= (dist2d-fl thx thy (rec-x mp 9999.0) (rec-y mp 9999.0))
                                     STAGE-SPINE-PATCH-RADIUS))
                          (fl+ s (patch-mineral-contents mp))
                          s))]
                   [(hash-has-key? th 'remaining-minerals)
                    (flmax 0.0 (fl->safe (hash-ref th 'remaining-minerals 0.0) 0.0))]
                   [else #f]))
               (define harv (th-harvester-count th))
               (define active?
                 (or (and rem-min (fl>= rem-min STAGE-SPINE-ACTIVE-MINERALS))
                     (and (not use-patches?) harv
                          (fl>= harv (exact->inexact STAGE-SPINE-ACTIVE-HARVESTERS)))))
               (define depleted?
                 (cond
                   [rem-min (fl< rem-min STAGE-SPINE-DEPLETED-MINERALS)]
                   [harv (fl<= harv (exact->inexact STAGE-SPINE-DEPLETED-HARVESTERS))]
                   [else #f]))
               (vector th thx thy d-home active? depleted?)))
           (define sorted-home-first
             (sort scored-ths (lambda (a b) (fl< (vector-ref a 3) (vector-ref b 3)))))
           (define home-two (take sorted-home-first 2))
           (define outer-ths (drop sorted-home-first 2))
           (define total-depleted-cnt
             (for/sum ([v (in-list sorted-home-first)])
               (if (vector-ref v 5) 1 0)))
           (define home-bases-depleted?
             (or (>= total-depleted-cnt 2)
                 (and (ormap (lambda (v) (vector-ref v 5)) home-two)
                      (not (ormap (lambda (v) (vector-ref v 4)) home-two)))))
           (define active-outer-ths
             (filter (lambda (v) (vector-ref v 4)) outer-ths))
           (cond
             [(and home-bases-depleted? (pair? active-outer-ths))
              ;; Pick active outer TownHall closest to home-xy (next rearward active spine base, never exposed furthest!)
              (define best-v
                (for/fold ([bv (car active-outer-ths)])
                          ([v (in-list (cdr active-outer-ths))])
                  (if (fl< (vector-ref v 3) (vector-ref bv 3)) v bv)))
              (define bthx (vector-ref best-v 1))
              (define bthy (vector-ref best-v 2))
              (define vx (fl- fex bthx))
              (define vy (fl- fey bthy))
              (define vd (flsqrt (fl+ (fl* vx vx) (fl* vy vy))))
              (if (fl> vd 0.1)
                  (cons (fl+ bthx (fl* STAGE-SPINE-FORWARD-BUFFER (fl/ vx vd)))
                        (fl+ bthy (fl* STAGE-SPINE-FORWARD-BUFFER (fl/ vy vd))))
                  (cons bthx bthy))]
             [else safe-home-fb])])])]))

;; =============================================================================
;; Context Builder (`O(N log N)` once per step)
;; =============================================================================

(define (build-combat-positioning-context
         combat-units
         enemy-units
         #:map-width [map-w 200.0]
         #:map-height [map-h 200.0]
         #:enemy-fallback-x [efx 100.0]
         #:enemy-fallback-y [efy 100.0]
         #:mining-frontier-anchor [mining-frontier-anchor #f]
         #:ally-ths [ally-ths '()]
         #:mineral-patches [mineral-patches '()])
  (define mw (flmax 64.0 (fl->safe map-w 200.0)))
  (define mh (flmax 64.0 (fl->safe map-h 200.0)))

  ;; 0. Rough ally combat centroid so Gap C2 anchors the enemy cluster to the nearest active clash
  (define-values (rough-ac rough-asx rough-asy)
    (for/fold ([c 0] [sx 0.0] [sy 0.0])
              ([u (in-list (or combat-units '()))]
               #:when (rec-xy? u))
      (values (add1 c) (fl+ sx (rec-x u 0.0)) (fl+ sy (rec-y u 0.0)))))
  (define rough-ax (if (> rough-ac 0) (fl/ rough-asx (exact->inexact rough-ac)) (fl->safe efx 100.0)))
  (define rough-ay (if (> rough-ac 0) (fl/ rough-asy (exact->inexact rough-ac)) (fl->safe efy 100.0)))

  ;; 1. Scan enemies once: collect visible points, air/splash/uphill records, and nearest clash anchor
  (define-values (ecnt-all e-vecs near-ex near-ey _near-ed air-pts splash-pts uphill-siege all-elev-enemies)
    (for/fold ([c 0] [evs '()] [nex #f] [ney #f] [ned +inf.0] [apts '()] [spts '()] [usge '()] [aev '()])
              ([e (in-list (or enemy-units '()))]
               #:when (and (rec-xy? e) (not (rec-snapshot? e))))
      (define raw (rec-raw-sym e))
      (define canon (sc2-canonical-unit-sym raw))
      (cond
        [(memq canon NON-COMBAT-IGNORE-SYMS)
         (values c evs nex ney ned apts spts usge aev)]
        [else
         (define ex (rec-x e efx))
         (define ey (rec-y e efy))
         (define ez (rec-z e))
         (define w (rec-supply-weight e))
         (define d-rough (dist2d-fl ex ey rough-ax rough-ay))
         (define closer? (or (not nex) (fl< d-rough ned)))
         ;; Strictly air-to-ground / ground-threatening combat flyers (exclude medivac,
         ;; warp-prism, raven, viper, overlord, overseer, observer, corruptor, viking-fighter)
         ;; so non-ground-attacking support air NEVER disables front-to-back ground screening!
         (define is-air?
           (and (or (memq raw ENEMY-AIR-COMBAT-ATTACKER-SYMS)
                    (memq canon ENEMY-AIR-COMBAT-ATTACKER-SYMS))
                #t))
         (define is-splash?
           (or (memq raw ENEMY-SPLASH-SYMS)
               (memq canon '(baneling colossus high-templar disruptor archon))))
         (define is-uphill-siege?
           (and ez
                (or (memq raw ENEMY-UPHILL-SIEGE-SYMS)
                    (and (eq? canon 'siege-tank) (eq? (hash-ref e 'sieged #f) #t))
                    (and (eq? canon 'lurker) (eq? (hash-ref e 'burrowed #f) #t)))))
         (values (add1 c)
                 (cons (vector ex ey w) evs)
                 (if closer? ex nex)
                 (if closer? ey ney)
                 (if closer? d-rough ned)
                 (if is-air? (cons (cons ex ey) apts) apts)
                 (if is-splash? (cons (cons ex ey) spts) spts)
                 (if is-uphill-siege? (cons (vector ex ey ez raw) usge) usge)
                 (if ez (cons (vector ex ey ez canon) aev) aev))])))

  ;; Build greedy spatial enemy clusters (`r = 18.0t`) for per-cluster combat axes
  (define raw-enemy-clusters
    (for/fold ([cls '()]) ([ev (in-list e-vecs)])
      (define ex (vector-ref ev 0))
      (define ey (vector-ref ev 1))
      (define ew (vector-ref ev 2))
      (let loop ([rem cls] [acc '()] [merged? #f])
        (cond
          [(null? rem)
           (if merged?
               (reverse acc)
               (reverse (cons (vector ex ey 1 ew) acc)))]
          [(not merged?)
           (define cl (car rem))
           (define cl-n (exact->inexact (vector-ref cl 2)))
           (define cl-cx (fl/ (vector-ref cl 0) cl-n))
           (define cl-cy (fl/ (vector-ref cl 1) cl-n))
           (if (fl<= (dist2d-fl ex ey cl-cx cl-cy) 18.0)
               (loop (cdr rem)
                     (cons (vector (fl+ (vector-ref cl 0) ex)
                                   (fl+ (vector-ref cl 1) ey)
                                   (add1 (vector-ref cl 2))
                                   (fl+ (vector-ref cl 3) ew))
                           acc)
                     #t)
               (loop (cdr rem) (cons cl acc) #f))]
          [else
           (loop (cdr rem) (cons (car rem) acc) #t)]))))
  ;; Finalize cluster centroids: `#(cx cy cnt str-sum ally-cx ally-cy fwd-ux fwd-uy perp-ux perp-uy)`
  (define enemy-cluster-axes
    (for/list ([cl (in-list raw-enemy-clusters)])
      (define n (exact->inexact (max 1 (vector-ref cl 2))))
      (define cl-cx (fl/ (vector-ref cl 0) n))
      (define cl-cy (fl/ (vector-ref cl 1) n))
      (define-values (ac-loc asx-loc asy-loc)
        (for/fold ([c 0] [sx 0.0] [sy 0.0])
                  ([u (in-list (or combat-units '()))]
                   #:when (rec-xy? u))
          (define ux (rec-x u 0.0))
          (define uy (rec-y u 0.0))
          (if (fl<= (dist2d-fl ux uy cl-cx cl-cy) 26.0)
              (values (add1 c) (fl+ sx ux) (fl+ sy uy))
              (values c sx sy))))
      (define lacx (if (> ac-loc 0) (fl/ asx-loc (exact->inexact ac-loc)) rough-ax))
      (define lacy (if (> ac-loc 0) (fl/ asy-loc (exact->inexact ac-loc)) rough-ay))
      (define cdx (fl- cl-cx lacx))
      (define cdy (fl- cl-cy lacy))
      (define cdn (flmax 0.1 (flsqrt (fl+ (fl* cdx cdx) (fl* cdy cdy)))))
      (define cfux (fl/ cdx cdn))
      (define cfuy (fl/ cdy cdn))
      (vector cl-cx cl-cy (vector-ref cl 2) (vector-ref cl 3)
              lacx lacy cfux cfuy (fl- cfuy) cfux)))

  ;; Loop 65 Gap C2: Compute engagement enemy centroid LOCALLY (`<= 22.0t` of nearest active clash)
  ;; so stray off-map scouts/Overlords/drops NEVER skew `fwd-ux/fwd-uy` or concave arcs!
  (define-values (ecnt esx esy e-str)
    (if (and (> ecnt-all 0) near-ex near-ey)
        (for/fold ([c 0] [sx 0.0] [sy 0.0] [estr 0.0]) ([ev (in-list e-vecs)])
          (define ex (vector-ref ev 0))
          (define ey (vector-ref ev 1))
          (define ew (vector-ref ev 2))
          (if (fl<= (dist2d-fl ex ey near-ex near-ey) 22.0)
              (values (add1 c) (fl+ sx ex) (fl+ sy ey) (fl+ estr ew))
              (values c sx sy estr)))
        (values 0 0.0 0.0 0.0)))

  (define ecx (if (> ecnt 0) (fl/ esx (exact->inexact ecnt)) (fl->safe efx 100.0)))
  (define ecy (if (> ecnt 0) (fl/ esy (exact->inexact ecnt)) (fl->safe efy 100.0)))

  ;; 2. Scan allies once to find local/overall army centroid + per-race frontlines & core centroids
  (define-values (acnt asx asy a-str
                  loc-ac loc-asx loc-asy
                  pfc pfx pfy
                  tfc tfx tfy
                  zfc zfx zfy
                  zdc zdx zdy
                  tbc tbx tby
                  pcc pcx pcy pcc-all pcx-all pcy-all
                  zcc zcx zcy zcc-all zcx-all zcy-all
                  has-breaker?
                  has-all-race-breaker?
                  ranged-list zerg-surr-list)
    (for/fold ([ac 0] [asx 0.0] [asy 0.0] [astr 0.0]
               [lac 0] [lasx 0.0] [lasy 0.0]
               [pfc 0] [pfx 0.0] [pfy 0.0]
               [tfc 0] [tfx 0.0] [tfy 0.0]
               [zfc 0] [zfx 0.0] [zfy 0.0]
               [zdc 0] [zdx 0.0] [zdy 0.0]
               [tbc 0] [tbx 0.0] [tby 0.0]
               [pcc 0] [pcx 0.0] [pcy 0.0] [pcca 0] [pcxa 0.0] [pcya 0.0]
               [zcc 0] [zcx 0.0] [zcy 0.0] [zcca 0] [zcxa 0.0] [zcya 0.0]
               [brk? #f]
               [all-brk? #f]
               [rng '()] [zsr '()])
              ([u (in-list (or combat-units '()))]
               #:when (rec-xy? u))
      (define raw (rec-raw-sym u))
      (define canon (sc2-canonical-unit-sym raw))
      (define ux (rec-x u 0.0))
      (define uy (rec-y u 0.0))
      (define d-e
        (if (pair? enemy-cluster-axes)
            (for/fold ([md (dist2d-fl ux uy ecx ecy)]) ([cl (in-list enemy-cluster-axes)])
              (flmin md (dist2d-fl ux uy (vector-ref cl 0) (vector-ref cl 1))))
            (dist2d-fl ux uy ecx ecy)))
      (define near-fight? (or (= ecnt 0) (fl<= d-e 26.0)))
      (define loc-ally? (or (= ecnt 0) (fl<= d-e 28.0)))
      ;; Include live-combat ranged units down to `3.5t` so in-combat concave widening has slots
      (define in-approach? (and (> ecnt 0) (fl>= d-e 3.5) (fl<= d-e 18.5)))
      (define is-pcore? (and (memq canon PROTOSS-CORE-SYMS) #t))
      (define is-zcore? (and (memq canon ZERG-CORE-SYMS) #t))
      (define is-zdur? (and near-fight? (memq canon ZERG-DURABLE-FRONT-SYMS) #t))
      (values (add1 ac) (fl+ asx ux) (fl+ asy uy) (fl+ astr (rec-supply-weight u))
              (if loc-ally? (add1 lac) lac)
              (if loc-ally? (fl+ lasx ux) lasx)
              (if loc-ally? (fl+ lasy uy) lasy)
              (if (and near-fight? (memq canon PROTOSS-FRONT-SYMS)) (add1 pfc) pfc)
              (if (and near-fight? (memq canon PROTOSS-FRONT-SYMS)) (fl+ pfx ux) pfx)
              (if (and near-fight? (memq canon PROTOSS-FRONT-SYMS)) (fl+ pfy uy) pfy)
              (if (and near-fight? (memq canon TERRAN-FRONT-SYMS)) (add1 tfc) tfc)
              (if (and near-fight? (memq canon TERRAN-FRONT-SYMS)) (fl+ tfx ux) tfx)
              (if (and near-fight? (memq canon TERRAN-FRONT-SYMS)) (fl+ tfy uy) tfy)
              (if (and near-fight? (memq canon ZERG-FRONT-SYMS)) (add1 zfc) zfc)
              (if (and near-fight? (memq canon ZERG-FRONT-SYMS)) (fl+ zfx ux) zfx)
              (if (and near-fight? (memq canon ZERG-FRONT-SYMS)) (fl+ zfy uy) zfy)
              (if is-zdur? (add1 zdc) zdc)
              (if is-zdur? (fl+ zdx ux) zdx)
              (if is-zdur? (fl+ zdy uy) zdy)
              (if (memq canon TERRAN-BIO-SYMS) (add1 tbc) tbc)
              (if (memq canon TERRAN-BIO-SYMS) (fl+ tbx ux) tbx)
              (if (memq canon TERRAN-BIO-SYMS) (fl+ tby uy) tby)
              (if (and near-fight? is-pcore?) (add1 pcc) pcc)
              (if (and near-fight? is-pcore?) (fl+ pcx ux) pcx)
              (if (and near-fight? is-pcore?) (fl+ pcy uy) pcy)
              (if is-pcore? (add1 pcca) pcca)
              (if is-pcore? (fl+ pcxa ux) pcxa)
              (if is-pcore? (fl+ pcya uy) pcya)
              (if (and near-fight? is-zcore?) (add1 zcc) zcc)
              (if (and near-fight? is-zcore?) (fl+ zcx ux) zcx)
              (if (and near-fight? is-zcore?) (fl+ zcy uy) zcy)
              (if is-zcore? (add1 zcca) zcca)
              (if is-zcore? (fl+ zcxa ux) zcxa)
              (if is-zcore? (fl+ zcya uy) zcya)
              (or brk? (and near-fight? (not (not (memq canon ZERG-UPHILL-BREAKER-SYMS)))))
              (or all-brk? (and near-fight? (not (not (memq canon ALL-RACE-UPHILL-BREAKER-SYMS)))))
              (if (and in-approach? (memq canon RANGED-CONCAVE-SYMS)) (cons u rng) rng)
              (if (and in-approach? (memq canon ZERG-SURROUND-SYMS)) (cons u zsr) zsr))))

  (define acx (cond [(> loc-ac 0) (fl/ loc-asx (exact->inexact loc-ac))]
                    [(> acnt 0)   (fl/ asx (exact->inexact acnt))]
                    [else         (fl- ecx 10.0)]))
  (define acy (cond [(> loc-ac 0) (fl/ loc-asy (exact->inexact loc-ac))]
                    [(> acnt 0)   (fl/ asy (exact->inexact acnt))]
                    [else         ecy]))
  (define dx (fl- ecx acx))
  (define dy (fl- ecy acy))
  (define dn (flmax 0.1 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
  (define fwd-ux (fl/ dx dn))
  (define fwd-uy (fl/ dy dn))
  (define perp-ux (fl- fwd-uy))
  (define perp-uy fwd-ux)

  (define (proj x y) (fl+ (fl* x fwd-ux) (fl* y fwd-uy)))

  (define pfcx (if (> pfc 0) (fl/ pfx (exact->inexact pfc)) acx))
  (define pfcy (if (> pfc 0) (fl/ pfy (exact->inexact pfc)) acy))
  (define tfcx (if (> tfc 0) (fl/ tfx (exact->inexact tfc)) acx))
  (define tfcy (if (> tfc 0) (fl/ tfy (exact->inexact tfc)) acy))
  ;; Anchor Zerg frontline to durable tanks (Roach/Ultralisk/Baneling) when >= 2 near the fight
  ;; so fast flanking Zerglings never pull z-front-proj forward and expose Hydralisks/Ravagers!
  (define eff-zfc (if (>= zdc 2) zdc zfc))
  (define zfcx (cond [(>= zdc 2) (fl/ zdx (exact->inexact zdc))]
                     [(> zfc 0)  (fl/ zfx (exact->inexact zfc))]
                     [else acx]))
  (define zfcy (cond [(>= zdc 2) (fl/ zdy (exact->inexact zdc))]
                     [(> zfc 0)  (fl/ zfy (exact->inexact zfc))]
                     [else acy]))
  (define tbcx (if (> tbc 0) (fl/ tbx (exact->inexact tbc)) acx))
  (define tbcy (if (> tbc 0) (fl/ tby (exact->inexact tbc)) acy))
  (define eff-pcc (if (> pcc 0) pcc pcc-all))
  (define eff-pcx (cond [(> pcc 0) (fl/ pcx (exact->inexact pcc))]
                        [(> pcc-all 0) (fl/ pcx-all (exact->inexact pcc-all))]
                        [else acx]))
  (define eff-pcy (cond [(> pcc 0) (fl/ pcy (exact->inexact pcc))]
                        [(> pcc-all 0) (fl/ pcy-all (exact->inexact pcc-all))]
                        [else acy]))
  (define eff-zcc (if (> zcc 0) zcc zcc-all))
  (define eff-zcx (cond [(> zcc 0) (fl/ zcx (exact->inexact zcc))]
                        [(> zcc-all 0) (fl/ zcx-all (exact->inexact zcc-all))]
                        [else acx]))
  (define eff-zcy (cond [(> zcc 0) (fl/ zcy (exact->inexact zcc))]
                        [(> zcc-all 0) (fl/ zcy-all (exact->inexact zcc-all))]
                        [else acy]))

  ;; Loop 65 Gap C1: Lower ranged concave minimum squad size `6 -> 4`
  (define ranged-ht
    (if (>= (length ranged-list) 4)
        (build-lateral-slot-table ranged-list ecx ecy perp-ux perp-uy)
        (hasheqv)))
  ;; Per-cluster ranged slot tables when >= 2 spatially distinct enemy fronts exist
  (define cluster-ranged-ht
    (if (and (>= (length enemy-cluster-axes) 2) (>= (length ranged-list) 4))
        (let ([out (make-hasheqv)]
              [buckets (make-vector (length enemy-cluster-axes) '())])
          (for ([u (in-list ranged-list)])
            (define ux (rec-x u 0.0))
            (define uy (rec-y u 0.0))
            (define best-i
              (for/fold ([bi 0] [bd +inf.0] #:result bi)
                        ([cl (in-list enemy-cluster-axes)]
                         [i (in-naturals)])
                (define d (dist2d-fl ux uy (vector-ref cl 0) (vector-ref cl 1)))
                (if (fl< d bd) (values i d) (values bi bd))))
            (vector-set! buckets best-i (cons u (vector-ref buckets best-i))))
          (for ([cl (in-list enemy-cluster-axes)]
                [i (in-naturals)])
            (define us (vector-ref buckets i))
            (when (>= (length us) 3)
              (define sub-ht
                (build-lateral-slot-table us
                                          (vector-ref cl 0) (vector-ref cl 1)
                                          (vector-ref cl 8) (vector-ref cl 9)))
              (for ([(uid sl) (in-hash sub-ht)])
                (hash-set! out uid sl))))
          out)
        ranged-ht))
  (define zerg-surr-ht
    (if (>= (length zerg-surr-list) 8)
        (build-lateral-slot-table zerg-surr-list ecx ecy perp-ux perp-uy)
        (hasheqv)))

  ;; Identify ranged units genuinely body-blocked in a back row behind >= 2 closer
  ;; friendly combat units along their local combat axis (so single-line squads never
  ;; scatter away from clean `'attack-unit` focus-fire coalescing!).
  (define ally-xy-vecs
    (for/list ([u (in-list (or combat-units '()))]
               #:when (rec-xy? u))
      (vector (rec-id u) (rec-x u 0.0) (rec-y u 0.0))))
  (define blocked-back-row-set
    (if (and (> ecnt 0) (>= (length ranged-list) 4))
        (for/fold ([s (seteqv)]) ([u (in-list ranged-list)])
          (define uid (rec-id u))
          (define ux (rec-x u 0.0))
          (define uy (rec-y u 0.0))
          (define-values (lfux lfuy lpux lpuy)
            (let ([best-cl
                   (and (pair? enemy-cluster-axes) (pair? (cdr enemy-cluster-axes))
                        (for/fold ([bc #f] [bd +inf.0] #:result bc) ([cl (in-list enemy-cluster-axes)])
                          (define d (dist2d-fl ux uy (vector-ref cl 0) (vector-ref cl 1)))
                          (if (fl< d bd) (values cl d) (values bc bd))))])
              (if best-cl
                  (values (vector-ref best-cl 6) (vector-ref best-cl 7)
                          (vector-ref best-cl 8) (vector-ref best-cl 9))
                  (values fwd-ux fwd-uy perp-ux perp-uy))))
          (define ahead-cnt
            (for/sum ([av (in-list ally-xy-vecs)]
                      #:when (not (= (vector-ref av 0) uid)))
              (define dx (fl- (vector-ref av 1) ux))
              (define dy (fl- (vector-ref av 2) uy))
              (define fwd-d (fl+ (fl* dx lfux) (fl* dy lfuy)))
              (define lat-d (flabs (fl+ (fl* dx lpux) (fl* dy lpuy))))
              (if (and (fl>= fwd-d 0.8) (fl<= fwd-d 6.0) (fl<= lat-d 2.5)) 1 0)))
          (if (>= ahead-cnt 2) (set-add s uid) s))
        (seteqv)))

  ;; Track friendly melee units actively engaging enemies (`<= 6.5t` of an enemy
  ;; combat unit or swinging) so ranged backline units step forward into weapon
  ;; range synchronously instead of freezing behind a pre-contact concave anchor!
  (define engaged-melee-pts
    (if (null? e-vecs)
        '()
        (for/list ([u (in-list (or combat-units '()))]
                   #:when (and (rec-xy? u)
                               (memq (rec-canon-sym u) FRIENDLY-MELEE-ENGAGE-SYMS)
                               (let ([ux (rec-x u 0.0)]
                                     [uy (rec-y u 0.0)])
                                 (or (fl> (rec-weapon-cooldown u) 0.0)
                                     (for/or ([ev (in-list e-vecs)])
                                       (fl<= (dist2d-fl ux uy (vector-ref ev 0) (vector-ref ev 1)) 6.5)))))) ; physics: 6.5t melee contact radius
          (cons (rec-x u 0.0) (rec-y u 0.0)))))

  (define enemy-detector-pts
    (for/fold ([acc '()])
              ([e (in-list (or enemy-units '()))]
               #:when (and (rec-xy? e) (not (rec-snapshot? e))))
      (define canon (rec-canon-sym e))
      (if (memq canon '(observer observer-siege-mode overseer overseer-siege-mode raven
                        missile-turret photon-cannon spore-crawler))
          (cons (cons (rec-x e efx) (rec-y e efy)) acc)
          acc)))

  (define-values (lurker-cnt lurker-sx lurker-sy ling-bane-sup ling-bane-list light-splash-list)
    (for/fold ([lc 0] [lsx 0.0] [lsy 0.0] [lbs 0.0] [lbl '()] [lsl '()])
              ([u (in-list (or combat-units '()))]
               #:when (rec-xy? u))
      (define raw (rec-raw-sym u))
      (define canon (sc2-canonical-unit-sym raw))
      (define ux (rec-x u 0.0))
      (define uy (rec-y u 0.0))
      (define d-ec (dist2d-fl ux uy ecx ecy))
      (define near-f? (or (= ecnt 0) (fl<= d-ec 26.0)))
      (define is-lurk?
        ;; Only burrowed Lurkers anchor a firing spine arc for rear-leashed Vipers;
        ;; mobile unburrowed Lurkers cannot shoot and must not pull Vipers past frontline units.
        (and near-f?
             (or (memq raw '(lurker-burrowed lurker-mp-burrowed))
                 (and (eq? canon 'lurker)
                      (hash? u)
                      (or (eq? (hash-ref u 'burrowed #f) #t)
                          (eq? (hash-ref u 'is-burrowed #f) #t))))))
      (define is-lb? (and (memq canon '(zergling baneling)) #t))
      (define lb-unit-sup (if (memq canon '(zergling baneling)) 0.5 0.0))
      (define is-light-sp?
        (and (> ecnt 0)
             (fl>= d-ec 3.5)
             (fl<= d-ec 16.5) ; physics: 3.5..16.5t covers 9..15t pre-contact anti-splash pre-split band
             (memq canon '(marine marauder zergling zealot stalker adept hydralisk roach ravager immortal reaper ghost sentry))))
      (values (if is-lurk? (add1 lc) lc)
              (if is-lurk? (fl+ lsx ux) lsx)
              (if is-lurk? (fl+ lsy uy) lsy)
              (if is-lb? (fl+ lbs lb-unit-sup) lbs)
              (if (and is-lb? (> ecnt 0) (fl>= d-ec 5.5) (fl<= d-ec 19.0)) (cons u lbl) lbl)
              (if is-light-sp? (cons u lsl) lsl))))

  (define lurker-cx (if (> lurker-cnt 0) (fl/ lurker-sx (exact->inexact lurker-cnt)) acx))
  (define lurker-cy (if (> lurker-cnt 0) (fl/ lurker-sy (exact->inexact lurker-cnt)) acy))
  (define ling-bane-slot-ht
    (if (and (fl>= ling-bane-sup 8.0) (>= (length ling-bane-list) 6)) ; pro-data: >=8.0 supply (>=16 Ling/Bane) unlocks 2-corridor flank
        (build-lateral-slot-table ling-bane-list ecx ecy perp-ux perp-uy)
        (hasheqv)))
  (define light-splash-slot-ht
    (if (>= (length light-splash-list) 3)
        (build-lateral-slot-table light-splash-list ecx ecy perp-ux perp-uy)
        (hasheqv)))

  (define ctx-spine-pt
    (if (and (null? (if (list? ally-ths) ally-ths '()))
             (not mining-frontier-anchor))
        #f
        (compute-active-mining-spine-anchor
         ally-ths ecx ecy
         #:mineral-patches mineral-patches
         #:explicit-anchor mining-frontier-anchor
         #:fallback-pt #f)))
  (define ctx-out
    (combat-pos-ctx
     ecnt ecx ecy fwd-ux fwd-uy perp-ux perp-uy
     pfc pfcx pfcy (proj pfcx pfcy)
     tfc tfcx tfcy (proj tfcx tfcy)
     eff-zfc zfcx zfcy (proj zfcx zfcy)
     tbc tbcx tbcy
     eff-pcc eff-pcx eff-pcy
     eff-zcc eff-zcx eff-zcy
     air-pts splash-pts uphill-siege
     has-breaker?
     (if (fl> e-str 0.01) (fl/ a-str e-str) 99.0)
     ranged-ht zerg-surr-ht
     mw mh))
  (pos-ctx-extra-put! ctx-out
                      (hasheq 'enemy-cluster-axes enemy-cluster-axes
                              'cluster-ranged-ht cluster-ranged-ht
                              'blocked-back-row-set blocked-back-row-set
                              'all-elev-enemies all-elev-enemies
                              'ally-has-all-race-breaker? has-all-race-breaker?
                              'engaged-melee-pts engaged-melee-pts
                              'enemy-detector-pts enemy-detector-pts
                              'lurker-cnt lurker-cnt
                              'lurker-cx lurker-cx
                              'lurker-cy lurker-cy
                              'ling-bane-supply ling-bane-sup
                              'ling-bane-slot-ht ling-bane-slot-ht
                              'light-splash-slot-ht light-splash-slot-ht
                              'mining-spine-anchor ctx-spine-pt))
  ctx-out)

;; True when a friendly melee unit within `max-r` (e.g. `14.0t`) of `(ux, uy)`
;; is already engaged in combat (`<= 6.5t` of enemy or actively swinging).
(define (friendly-melee-engaged-within? pos-ctx ux uy max-r)
  (define ex (pos-ctx-extra pos-ctx))
  (define mpts (and (hash? ex) (hash-ref ex 'engaged-melee-pts '())))
  (and (pair? mpts)
       (for/or ([mp (in-list mpts)])
         (fl<= (dist2d-fl ux uy (car mp) (cdr mp)) max-r))))

;; Per-cluster combat axis lookup: returns `(values ecx ecy fwd-ux fwd-uy perp-ux perp-uy)`
;; oriented to the nearest active enemy cluster to `(ux, uy)` (falls back to global axis).
(define (compute-local-cluster-axis pos-ctx ux uy)
  (cond
    [(not (combat-pos-ctx? pos-ctx))
     (values 100.0 100.0 1.0 0.0 0.0 1.0)]
    [else
     (define ex (pos-ctx-extra pos-ctx))
     (define cls (and (hash? ex) (hash-ref ex 'enemy-cluster-axes '())))
     (cond
       [(and (pair? cls) (pair? (cdr cls)))
        (define fux0 (fl->safe ux (combat-pos-ctx-enemy-cx pos-ctx)))
        (define fuy0 (fl->safe uy (combat-pos-ctx-enemy-cy pos-ctx)))
        (define best-cl
          (for/fold ([bc #f] [bd +inf.0] #:result bc) ([cl (in-list cls)])
            (define d (dist2d-fl fux0 fuy0 (vector-ref cl 0) (vector-ref cl 1)))
            (if (fl< d bd) (values cl d) (values bc bd))))
        (if best-cl
            (values (vector-ref best-cl 0) (vector-ref best-cl 1)
                    (vector-ref best-cl 6) (vector-ref best-cl 7)
                    (vector-ref best-cl 8) (vector-ref best-cl 9))
            (values (combat-pos-ctx-enemy-cx pos-ctx) (combat-pos-ctx-enemy-cy pos-ctx)
                    (combat-pos-ctx-fwd-ux pos-ctx) (combat-pos-ctx-fwd-uy pos-ctx)
                    (combat-pos-ctx-perp-ux pos-ctx) (combat-pos-ctx-perp-uy pos-ctx)))]
       [else
        (values (combat-pos-ctx-enemy-cx pos-ctx) (combat-pos-ctx-enemy-cy pos-ctx)
                (combat-pos-ctx-fwd-ux pos-ctx) (combat-pos-ctx-fwd-uy pos-ctx)
                (combat-pos-ctx-perp-ux pos-ctx) (combat-pos-ctx-perp-uy pos-ctx))])]))

;; =============================================================================
;; 1. Speed-Matched Front-to-Back Advance (`6..16t` approach)
;; =============================================================================
;; Holds faster/fragile midliners behind slower frontliners ONLY when:
;;   - Matching frontliners exist in the advancing group (`front-cnt >= 1`),
;;   - Unit is in the approach window (`6.0t <= d-target <= 16.0t`) AND strictly
;;     outside weapon firing range (`d-target > weapon-range + 1.0t`),
;;   - Unit is currently ahead of `(front-proj - desired-rear-offset + 0.35)`.
;; Returns `(values hold-x hold-y)` or `(values #f #f)` when no hold is needed.

(define (compute-front-to-back-advance-pt pos-ctx u target-x target-y weapon-range)
  (cond
    [(or (not (combat-pos-ctx? pos-ctx))
         (= (combat-pos-ctx-enemy-cnt pos-ctx) 0))
     (values #f #f)]
    [else
     (define sym (rec-canon-sym u))
     (define ux (rec-x u 0.0))
     (define uy (rec-y u 0.0))
     (define ftx (fl->safe target-x (combat-pos-ctx-enemy-cx pos-ctx)))
     (define fty (fl->safe target-y (combat-pos-ctx-enemy-cy pos-ctx)))
     (define d-tgt (dist2d-fl ux uy ftx fty))
     (define wr (fl->safe weapon-range 5.0))
     (define-values (fcnt fcx fcy fproj rear-off min-app-d max-app-d)
       (cond
         [(memq sym PROTOSS-MID-SYMS)
          ;; L58-HOLD Bug #3a fix: tighten Protoss Stalker/Adept offset to `1.2t` within `8..14t` approach
          ;; so Stalkers stay wide & ready to fire (`attack-pos` at call sites, never `'move`)!
          (values (combat-pos-ctx-p-front-cnt pos-ctx)
                  (combat-pos-ctx-p-front-cx pos-ctx)
                  (combat-pos-ctx-p-front-cy pos-ctx)
                  (combat-pos-ctx-p-front-proj pos-ctx)
                  1.2 8.0 14.0)]
         [(memq sym PROTOSS-HEAVY-BACK-SYMS)
          (values (combat-pos-ctx-p-front-cnt pos-ctx)
                  (combat-pos-ctx-p-front-cx pos-ctx)
                  (combat-pos-ctx-p-front-cy pos-ctx)
                  (combat-pos-ctx-p-front-proj pos-ctx)
                  2.8 6.0 18.0)] ; physics: 2.8t rear screen offset across 6.0..18.0t approach (covers 14t Tempest)
         [(memq sym TERRAN-MID-SYMS)
          (values (combat-pos-ctx-t-front-cnt pos-ctx)
                  (combat-pos-ctx-t-front-cx pos-ctx)
                  (combat-pos-ctx-t-front-cy pos-ctx)
                  (combat-pos-ctx-t-front-proj pos-ctx)
                  1.2 6.0 16.0)]
         [(memq sym ZERG-MID-SYMS)
          (values (combat-pos-ctx-z-front-cnt pos-ctx)
                  (combat-pos-ctx-z-front-cx pos-ctx)
                  (combat-pos-ctx-z-front-cy pos-ctx)
                  (combat-pos-ctx-z-front-proj pos-ctx)
                  2.2 6.0 16.0)]
         [else
          (values 0 0.0 0.0 0.0 0.0 6.0 16.0)]))
     (cond
       [(or (= fcnt 0)
            (fl< d-tgt min-app-d)
            (fl> d-tgt max-app-d)
            (fl<= d-tgt (fl+ wr 1.0))
            ;; Release ranged units synchronously once our race frontline anchor
            ;; itself is already engaged inside `<= 6.5t` of the enemy target!
            (fl<= (dist2d-fl fcx fcy ftx fty) 6.5))
        (values #f #f)]
       [else
        (define fux (combat-pos-ctx-fwd-ux pos-ctx))
        (define fuy (combat-pos-ctx-fwd-uy pos-ctx))
        (define pux (combat-pos-ctx-perp-ux pos-ctx))
        (define puy (combat-pos-ctx-perp-uy pos-ctx))
        (define u-proj (fl+ (fl* ux fux) (fl* uy fuy)))
        ;; Never hold an anti-air unit behind ground-only frontliners when enemy air attackers are within 16t!
        (define enemy-air-near?
          (and (memq sym '(hydralisk stalker marine sentry))
               (for/or ([ap (in-list (combat-pos-ctx-enemy-air-pts pos-ctx))])
                 (fl<= (dist2d-fl ux uy (car ap) (cdr ap)) 16.0))))
        ;; Only hold back when genuinely role-inverted (at or ahead of the frontline centroid!)
        ;; AND frontline is within 10.5t (part of the same advancing group!)
        (if (and (not enemy-air-near?)
                 (fl>= u-proj (fl- fproj 0.25))
                 (fl<= (dist2d-fl ux uy fcx fcy) 10.5))
            (let* ([lat-off (clamp-fl (fl+ (fl* (fl- ux fcx) pux)
                                           (fl* (fl- uy fcy) puy))
                                      -3.5 3.5)]
                   [hx (clamp-fl (fl+ (fl- fcx (fl* rear-off fux)) (fl* lat-off pux))
                                 4.0 (fl- (combat-pos-ctx-map-w pos-ctx) 4.0))]
                   [hy (clamp-fl (fl+ (fl- fcy (fl* rear-off fuy)) (fl* lat-off puy))
                                 4.0 (fl- (combat-pos-ctx-map-h pos-ctx) 4.0))])
              (values hx hy))
            (values #f #f))])]))

;; =============================================================================
;; 2. All-Race Caster Rear Leash (`-2.0..-3.5t` behind Race Frontline / Core)
;; =============================================================================
;; Keeps Terran (`medivac`, `raven`, `ghost`), Protoss (`high-templar`, `sentry`,
;; `disruptor`, `colossus`), and Zerg (`infestor`, `viper`, unburrowed `lurker`)
;; tethered `-2.0..-3.5t` behind their race's frontline/combat core along the
;; enemy-facing axis so high-value casters NEVER drift in front of meatshields!
;; Returns `(values leash-x leash-y)` or `(values #f #f)`.

(define (compute-caster-rear-leash-pt pos-ctx u
                                      #:rear-dist [rear-dist 2.5]
                                      #:max-ahead-tol [max-ahead-tol #f]
                                      #:enemy-fallback-x [efx #f]
                                      #:enemy-fallback-y [efy #f])
  (cond
    [(not (combat-pos-ctx? pos-ctx))
     (values #f #f)]
    [else
     (define raw-sym (rec-raw-sym u))
     (define sym (sc2-canonical-unit-sym raw-sym))
     (define burrowed?
       (and (hash? u)
            (or (memq raw-sym '(lurker-burrowed lurker-mp-burrowed infestor-burrowed))
                (eq? (hash-ref u 'burrowed #f) #t)
                (eq? (hash-ref u 'is-burrowed #f) #t))))
     (define ex-meta (pos-ctx-extra pos-ctx))
     (define lurk-cnt (if (hash? ex-meta) (hash-ref ex-meta 'lurker-cnt 0) 0))
     (define-values (anchor-cnt bcx bcy)
       (cond
         [(memq sym TERRAN-CASTER-SYMS)
          (if (>= (combat-pos-ctx-t-bio-cnt pos-ctx) 2)
              (values (combat-pos-ctx-t-bio-cnt pos-ctx)
                      (combat-pos-ctx-t-bio-cx pos-ctx)
                      (combat-pos-ctx-t-bio-cy pos-ctx))
              (values (combat-pos-ctx-t-front-cnt pos-ctx)
                      (combat-pos-ctx-t-front-cx pos-ctx)
                      (combat-pos-ctx-t-front-cy pos-ctx)))]
         [(memq sym PROTOSS-CASTER-SYMS)
          (if (>= (combat-pos-ctx-p-front-cnt pos-ctx) 2)
              (values (combat-pos-ctx-p-front-cnt pos-ctx)
                      (combat-pos-ctx-p-front-cx pos-ctx)
                      (combat-pos-ctx-p-front-cy pos-ctx))
              (values (combat-pos-ctx-p-core-cnt pos-ctx)
                      (combat-pos-ctx-p-core-cx pos-ctx)
                      (combat-pos-ctx-p-core-cy pos-ctx)))]
         [(and (eq? sym 'viper) (>= lurk-cnt 2) (hash? ex-meta))
          ;; Tether Vipers 2.5t behind the Lurker arc when >= 2 Lurkers anchor the front
          (values lurk-cnt
                  (hash-ref ex-meta 'lurker-cx 0.0)
                  (hash-ref ex-meta 'lurker-cy 0.0))]
         [(and (not burrowed?) (memq sym ZERG-CASTER-SYMS))
          (if (>= (combat-pos-ctx-z-front-cnt pos-ctx) 2)
              (values (combat-pos-ctx-z-front-cnt pos-ctx)
                      (combat-pos-ctx-z-front-cx pos-ctx)
                      (combat-pos-ctx-z-front-cy pos-ctx))
              (values (combat-pos-ctx-z-core-cnt pos-ctx)
                      (combat-pos-ctx-z-core-cx pos-ctx)
                      (combat-pos-ctx-z-core-cy pos-ctx)))]
         [else (values 0 0.0 0.0)]))
     (cond
       [(< anchor-cnt 2)
        (values #f #f)]
       [else
        (define ux (rec-x u 0.0))
        (define uy (rec-y u 0.0))
        (define d-bio (dist2d-fl ux uy bcx bcy))
        (cond
          [(fl> d-bio 18.0)
           ;; Far across the map (e.g. separate drop/scout): do not yank back
           (values #f #f)]
          [else
           (define ecx (if (> (combat-pos-ctx-enemy-cnt pos-ctx) 0)
                           (combat-pos-ctx-enemy-cx pos-ctx)
                           (fl->safe (or efx (+ bcx 10.0)) (+ bcx 10.0))))
           (define ecy (if (> (combat-pos-ctx-enemy-cnt pos-ctx) 0)
                           (combat-pos-ctx-enemy-cy pos-ctx)
                           (fl->safe (or efy bcy) bcy)))
           (define dx (fl- ecx bcx))
           (define dy (fl- ecy bcy))
           (define dn (flmax 0.1 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
           (define fux (fl/ dx dn))
           (define fuy (fl/ dy dn))
           (define caster-proj (fl+ (fl* (fl- ux bcx) fux) (fl* (fl- uy bcy) fuy)))
           (define d-enemy (dist2d-fl ux uy ecx ecy))
           (define ghost-cloaked-emp-lead?
             (and (eq? sym 'ghost)
                  (hash? u)
                  (fl>= d-enemy 7.0)
                  (fl<= d-enemy 13.5)
                  (fl>= (fl->safe (hash-ref u 'energy 0.0) 0.0) 75.0)
                  (let ([clk (hash-ref u 'cloak #f)]
                        [bs (hash-ref u 'buffs '())])
                    (and (not (eqv? clk 2))
                         (not (eq? clk 'cloaked-detected))
                         (or (eq? (hash-ref u 'cloaked? #f) #t)
                             (eq? (hash-ref u 'cloaked #f) #t)
                             (memv clk '(1 3))
                             (memq clk '(cloaked cloaked-allied))
                             (and (list? bs)
                                  (ormap (lambda (b)
                                           (or (eq? b 'ghost-cloak)
                                               (eq? b 'personal-cloaking)
                                               (eq? b 'cloaked)
                                               (eqv? b 8)))
                                         bs)))))
                  (let ([dets (if (hash? ex-meta) (hash-ref ex-meta 'enemy-detector-pts '()) '())])
                    (not (for/or ([dp (in-list dets)])
                           (fl<= (dist2d-fl ux uy (car dp) (cdr dp)) 11.5))))))
           (define tol
             (fl->safe (or max-ahead-tol
                           (cond
                             [(eq? sym 'medivac) -2.5] ; physics: -2.5t Medivac rear pocket behind Bio
                             [(memq sym '(raven high-templar disruptor infestor viper)) -0.5] ; physics: -0.5t fragile caster leash
                             [(memq sym '(colossus tempest carrier brood-lord broodlord)) -0.8] ; physics: -0.8t backline artillery/capital leash behind screen
                             [(memq sym '(sentry lurker lurker-mp siege-tank liberator)) 0.2] ; physics: 0.2t mid-backline tolerance
                             [ghost-cloaked-emp-lead?
                              (if (fl>= (fl->safe (hash-ref u 'energy 0.0) 0.0) 125.0) 3.5 3.0)] ; physics: cloaked EMP Ghost lead
                             [else 1.0])) ; physics: 1.0t default ahead tolerance
                       0.5)) ; physics: 0.5t fallback tolerance
           (define eff-rdist
             (if (and (eq? sym 'viper) (>= lurk-cnt 2)) 2.5 rear-dist))
           (define rdist
             (if (eq? sym 'medivac)
                 (clamp-fl (fl->safe eff-rdist 3.8) 3.0 4.5) ; physics: 3.0-4.5t Medivac rear tether behind Bio
                 (clamp-fl (fl->safe eff-rdist 2.5) 2.0 3.5)))
           (define lx (clamp-fl (fl- bcx (fl* rdist fux)) 4.0 (fl- (combat-pos-ctx-map-w pos-ctx) 4.0)))
           (define ly (clamp-fl (fl- bcy (fl* rdist fuy)) 4.0 (fl- (combat-pos-ctx-map-h pos-ctx) 4.0)))
           (define needs-leash?
             (cond
               [(eq? sym 'ghost)
                ;; Pull Ghosts back ONLY when drifting > 1.0t ahead of Bio while approaching (> 6.5t)
                (and (fl> caster-proj tol)
                     (fl> d-enemy 6.5))]
               [(eq? sym 'medivac)
                ;; Tether Medivacs strictly 3.0-4.5t behind Bio centroid so they never drift forward over enemy AA
                (or (fl> caster-proj tol)
                    (fl> (dist2d-fl ux uy lx ly) 2.2))]
               [(eq? sym 'raven)
                (fl> caster-proj tol)]
               [(memq sym '(high-templar disruptor))
                (and (fl> caster-proj tol)
                     (fl> d-enemy 6.0))]
               [(eq? sym 'sentry)
                ;; Loop 65B (`#1861`/`#1862`): Exempt energy-ready Sentries (`>= 50` energy) inside
                ;; `<= 11.5t` unless drifting `> 1.2t` ahead of core, so Force Field (`<= 9.0t`) fires!
                (define s-en (fl->safe (hash-ref u 'energy 50.0) 50.0))
                (and (fl> d-enemy 6.5)
                     (or (fl> caster-proj 1.2)
                         (and (fl> caster-proj tol)
                              (or (fl> d-enemy 11.5)
                                  (fl< s-en 50.0)))))]
               [(eq? sym 'viper)
                ;; Exempt cast-ready Vipers (>= 75 energy) inside <= 14.0t approach envelope unless
                ;; drifting > 2.2t ahead of core, so Abduct (9.0t) / Blinding Cloud (11.0t) / PBomb (8.0t) fire!
                (define v-en (fl->safe (hash-ref u 'energy 0.0) 0.0))
                (define cast-approach?
                  (and (fl>= v-en 75.0) ; physics: 75e Abduct / Consume spell threshold
                       (fl<= d-enemy 14.0))) ; physics: 14.0t Viper approach-to-9t-Abduct envelope
                (cond
                  [cast-approach?
                   (and (fl> d-enemy 6.5)
                        (fl> caster-proj 2.2))] ; physics: allow up to 2.2t lead over Hydra/Lurker line to reach 9.0t cast range
                  [(>= lurk-cnt 2)
                   (or (fl> caster-proj tol)
                       (fl> (dist2d-fl ux uy lx ly) 3.5))]
                  [else
                   (and (fl> caster-proj tol)
                        (fl> d-enemy 6.5))])]
               [(eq? sym 'infestor)
                (and (fl> caster-proj tol)
                     (fl> d-enemy 6.5))] ; physics: >6.5t Infestor approach leash
               [(memq sym '(colossus tempest carrier brood-lord broodlord))
                (fl> caster-proj tol)]
               [(memq sym '(siege-tank liberator))
                (and (fl> caster-proj tol)
                     (fl> d-enemy 7.0))] ; physics: >7.0t mobile Siege Tank / Liberator rear screen leash
               [(memq sym '(lurker lurker-mp))
                (and (not burrowed?)
                     (fl> caster-proj tol)
                     (fl> d-enemy 9.0))] ; physics: >9.0t unburrowed Lurker approach leash
               [else #f]))
           (if needs-leash?
               (values lx ly)
               (values #f #f))])])]))

;; =============================================================================
;; 3a. Zerg Two-Wing Surround (`>= 8` Zerglings only, outer `40%` wings, `'attack-pos`)
;; =============================================================================
;; Fans the outer `40%` (`left 20%`, `right 20%`) of an approaching Zergling pack
;; `±3.0..4.0t` perpendicular to the enemy vector curving `+1.5t` around the flanks.
;; Center `60%` advances straight. ALWAYS returns `use-move? = #f` (`'attack-pos`)
;; and rejects unpathable points when optional `#:pathable?` predicate is supplied.
;; Returns `(values wx wy #f)` or `(values #f #f #f)`.

(define (compute-zerg-surround-wing-pt pos-ctx u enemy-units
                                       #:pathable? [pathable? #f])
  (cond
    [(or (not (combat-pos-ctx? pos-ctx))
         (= (combat-pos-ctx-enemy-cnt pos-ctx) 0)
         (not (memq (rec-canon-sym u) ZERG-SURROUND-SYMS)))
     (values #f #f #f)]
    [else
     (define uid (rec-id u))
     (define slot (hash-ref (combat-pos-ctx-zerg-surround-slot-ht pos-ctx) uid #f))
     (cond
       [(not (pair? slot)) (values #f #f #f)]
       [else
        (define idx (car slot))
        (define tot (cdr slot))
        (define wing-k (max 1 (inexact->exact (floor (* 0.20 tot)))))
        (define wing-sign
          (cond
            [(< idx wing-k) -1.0]
            [(>= idx (- tot wing-k)) 1.0]
            [else 0.0]))
        (cond
          [(fl= wing-sign 0.0) (values #f #f #f)]
          [else
           (define ux (rec-x u 0.0))
           (define uy (rec-y u 0.0))
           (define ecx (combat-pos-ctx-enemy-cx pos-ctx))
           (define ecy (combat-pos-ctx-enemy-cy pos-ctx))
           (define d-ec (dist2d-fl ux uy ecx ecy))
           (cond
             [(or (fl< d-ec 6.0) (fl> d-ec 15.0))
              (values #f #f #f)]
             [else
              ;; If an enemy is already within <= 4.5t of this wing unit, stop flanking & bite!
              (define close-interceptor?
                (for/or ([e (in-list (or enemy-units '()))]
                         #:when (and (rec-xy? e) (not (rec-snapshot? e))))
                  (fl<= (dist2d-fl ux uy (rec-x e 9999.0) (rec-y e 9999.0)) 4.5)))
              (if close-interceptor?
                  (values #f #f #f)
                  (let* ([fux (combat-pos-ctx-fwd-ux pos-ctx)]
                         [fuy (combat-pos-ctx-fwd-uy pos-ctx)]
                         [pux (combat-pos-ctx-perp-ux pos-ctx)]
                         [puy (combat-pos-ctx-perp-uy pos-ctx)]
                         ;; Narrowed lateral offset `3.0..4.0t` scaling mildly with rank on outer wing
                         [wing-frac (if (fl< wing-sign 0.0)
                                        (fl/ (exact->inexact (- wing-k idx)) (exact->inexact (max 1 wing-k)))
                                        (fl/ (exact->inexact (+ 1 (- idx (- tot wing-k)))) (exact->inexact (max 1 wing-k))))]
                         [lat-r (fl+ 3.0 (fl* 1.0 (clamp-fl wing-frac 0.0 1.0)))]
                         [fwd-curve 1.5]
                         [wx (clamp-fl (fl+ ecx (fl+ (fl* (fl* wing-sign lat-r) pux)
                                                     (fl* fwd-curve fux)))
                                       4.0 (fl- (combat-pos-ctx-map-w pos-ctx) 4.0))]
                         [wy (clamp-fl (fl+ ecy (fl+ (fl* (fl* wing-sign lat-r) puy)
                                                     (fl* fwd-curve fuy)))
                                       4.0 (fl- (combat-pos-ctx-map-h pos-ctx) 4.0))])
                    ;; L58-HOLD Bug #3a fix: ALWAYS return `use-move? = #f` (`'attack-pos`) and
                    ;; honor optional `#:pathable?` wall/choke rejection!
                    (if (and (procedure? pathable?) (not (pathable? wx wy)))
                        (values #f #f #f)
                        (values wx wy #f))))])])])]))

;; =============================================================================
;; 3b. Zerg Uphill Ramp Brake (strict `z` elevation diff `>= 1.5` vs Tank/Lurker)
;; =============================================================================
;; Holds Zerg ground units outside an uphill high-ground ramp guarded by entrenched
;; Sieged Tanks or Burrowed Lurkers (`enemy-z - ally-z >= 1.5`) when we lack
;; Ravager Bile / air / Viper / `>= 1.60x` overwhelming army advantage.
;; Flat-ground battles (`enemy-z - ally-z < 1.5`) ALWAYS return `(values #f #f)`!

(define (zerg-uphill-ramp-hold-pt pos-ctx u)
  (cond
    [(or (not (combat-pos-ctx? pos-ctx))
         (null? (combat-pos-ctx-enemy-uphill-siege pos-ctx))
         (combat-pos-ctx-ally-has-uphill-breaker? pos-ctx)
         (fl>= (combat-pos-ctx-ally-strength-ratio pos-ctx) 1.60))
     (values #f #f)]
    [else
     (define sym (rec-canon-sym u))
     (define uz (rec-z u))
     (cond
       [(or (not uz) (not (memq sym ZERG-GROUND-HOLD-SYMS)))
        (values #f #f)]
       [else
        (define ux (rec-x u 0.0))
        (define uy (rec-y u 0.0))
        (define-values (best-sv best-d)
          (for/fold ([bs #f] [bd +inf.0]) ([sv (in-list (combat-pos-ctx-enemy-uphill-siege pos-ctx))])
            (define sx (vector-ref sv 0))
            (define sy (vector-ref sv 1))
            (define sz (vector-ref sv 2))
            (if (fl>= (fl- sz uz) 1.5)
                (let ([d (dist2d-fl ux uy sx sy)])
                  (if (and (fl<= d 16.5) (fl< d bd))
                      (values sv d)
                      (values bs bd)))
                (values bs bd))))
        (if (not best-sv)
            (values #f #f)
            (let* ([sx (vector-ref best-sv 0)]
                   [sy (vector-ref best-sv 1)]
                   [dx (fl- ux sx)]
                   [dy (fl- uy sy)]
                   [dn (flmax 0.1 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
                   [hold-r 15.0]
                   [hx (clamp-fl (fl+ sx (fl* hold-r (fl/ dx dn)))
                                 4.0 (fl- (combat-pos-ctx-map-w pos-ctx) 4.0))]
                   [hy (clamp-fl (fl+ sy (fl* hold-r (fl/ dy dn)))
                                 4.0 (fl- (combat-pos-ctx-map-h pos-ctx) 4.0))])
              (values hx hy)))])]))

;; =============================================================================
;; 3c. All-Race Uphill Ramp Brake (Protoss, Terran & Zerg)
;; =============================================================================
;; Holds non-flying ground combat units outside an uphill ramp/cliff (`sz - uz >= 1.5`)
;; guarded by entrenched uphill siege (`15.0t` standoff) OR high-ground enemy combat
;; (`>= 2` uphill units, `11.5t` standoff) when we lack high-ground vision/breakers
;; and lack overwhelming strength (`< 1.55x`). Flat ground ALWAYS returns `(values #f #f)`!

(define (all-race-uphill-ramp-hold-pt pos-ctx u
                                      #:high-ground-vision? [hg-vision? #f]
                                      #:strength-ratio [str-ratio-arg #f])
  (cond
    [(or (not (combat-pos-ctx? pos-ctx))
         (not (hash? u))
         (rec-flying? u))
     (values #f #f)]
    [else
     (define sym (rec-canon-sym u))
     (define uz (rec-z u))
     (define eff-str
       (if (real? str-ratio-arg)
           (fl->safe str-ratio-arg 1.0)
           (combat-pos-ctx-ally-strength-ratio pos-ctx)))
     (define ex-meta (pos-ctx-extra pos-ctx))
     (define has-breaker?
       (or (combat-pos-ctx-ally-has-uphill-breaker? pos-ctx)
           (and (hash? ex-meta) (hash-ref ex-meta 'ally-has-all-race-breaker? #f))))
     (cond
       [(or (not uz)
            (not (memq sym ALL-RACE-GROUND-HOLD-SYMS))
            (fl>= eff-str 1.55))
        (values #f #f)]
       [else
        (define ux (rec-x u 0.0))
        (define uy (rec-y u 0.0))
        ;; 1. Entrenched uphill siege (Tank/Lurker) holds unless we have breakers
        (define-values (best-sv best-sd)
          (if has-breaker?
              (values #f +inf.0)
              (for/fold ([bs #f] [bd +inf.0])
                        ([sv (in-list (combat-pos-ctx-enemy-uphill-siege pos-ctx))])
                (define sx (vector-ref sv 0))
                (define sy (vector-ref sv 1))
                (define sz (vector-ref sv 2))
                (if (fl>= (fl- sz uz) 1.5)
                    (let ([d (dist2d-fl ux uy sx sy)])
                      (if (and (fl>= d 5.5) (fl<= d 16.5) (fl< d bd))
                          (values sv d)
                          (values bs bd)))
                    (values bs bd)))))
        ;; 2. General uphill high-ground enemy combat (`>= 2` uphill units within `15.5t`)
        ;;    holds when we lack high-ground vision and lack overwhelming advantage
        (define all-ev (if (hash? ex-meta) (hash-ref ex-meta 'all-elev-enemies '()) '()))
        (define-values (up-cnt up-sx up-sy best-ud)
          (if (or best-sv hg-vision?)
              (values 0 0.0 0.0 +inf.0)
              (for/fold ([c 0] [sx 0.0] [sy 0.0] [bd +inf.0])
                        ([ev (in-list all-ev)])
                (define ex (vector-ref ev 0))
                (define ey (vector-ref ev 1))
                (define ez (vector-ref ev 2))
                (if (fl>= (fl- ez uz) 1.5)
                    (let ([d (dist2d-fl ux uy ex ey)])
                      (if (fl<= d 15.5)
                          (values (add1 c) (fl+ sx ex) (fl+ sy ey) (flmin bd d))
                          (values c sx sy bd)))
                    (values c sx sy bd)))))
        (cond
          [best-sv
           (define sx (vector-ref best-sv 0))
           (define sy (vector-ref best-sv 1))
           (define dx (fl- ux sx))
           (define dy (fl- uy sy))
           (define dn (flmax 0.1 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
           (define hold-r 15.0)
           (values (clamp-fl (fl+ sx (fl* hold-r (fl/ dx dn)))
                             4.0 (fl- (combat-pos-ctx-map-w pos-ctx) 4.0))
                   (clamp-fl (fl+ sy (fl* hold-r (fl/ dy dn)))
                             4.0 (fl- (combat-pos-ctx-map-h pos-ctx) 4.0)))]
          [(and (>= up-cnt 2) (fl>= best-ud 5.5) (fl<= best-ud 15.0))
           (define sx (fl/ up-sx (exact->inexact up-cnt)))
           (define sy (fl/ up-sy (exact->inexact up-cnt)))
           (define dx (fl- ux sx))
           (define dy (fl- uy sy))
           (define dn (flmax 0.1 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
           (define hold-r 11.5)
           (values (clamp-fl (fl+ sx (fl* hold-r (fl/ dx dn)))
                             4.0 (fl- (combat-pos-ctx-map-w pos-ctx) 4.0))
                   (clamp-fl (fl+ sy (fl* hold-r (fl/ dy dn)))
                             4.0 (fl- (combat-pos-ctx-map-h pos-ctx) 4.0)))]
          [else (values #f #f)])])]))

;; =============================================================================
;; 3d. High-Ground Friendly Sieged Tank Ramp Hold
;; =============================================================================
;; Keeps ground screen units (`marine`, `marauder`, `hellbat`, `ghost`) on high
;; ground behind/beside friendly `siege-tank-sieged` units (`|tz - uz| < 1.2`)
;; when visible ground enemies sit on lower elevation (`uz - ez >= 1.5`) inside
;; our Tanks' shelling zone (`<= 14.5t`) and ZERO enemies have climbed onto our
;; high ground (`|ez - uz| < 1.2` within `<= 8.5t`). Prevents Bio from running
;; downhill into low-ground enemy Tank splash while our Tanks shell for free!
;; Returns `(values hold-x hold-y)` or `(values #f #f)`.

(define HIGHGROUND-TANK-SCREEN-SYMS '(marine marauder hellbat ghost))

(define (compute-highground-tank-hold-pt pos-ctx u ally-units enemy-units
                                         #:weapon-range [weapon-range 5.0])
  (cond
    [(or (not (hash? u))
         (not (rec-xy? u))
         (rec-flying? u)
         (not (memq (rec-canon-sym u) HIGHGROUND-TANK-SCREEN-SYMS)))
     (values #f #f)]
    [else
     (define uz (rec-z u))
     (cond
       [(not uz) (values #f #f)]
       [else
        (define ux (rec-x u 0.0))
        (define uy (rec-y u 0.0))
        (define wr (fl->safe weapon-range 5.0))
        (define-values (tcnt tsx tsy)
          (for/fold ([c 0] [sx 0.0] [sy 0.0])
                    ([a (in-list (or ally-units '()))]
                     #:when (and (hash? a) (rec-xy? a)))
            (define raw-a (rec-raw-sym a))
            (define az (rec-z a))
            (if (and (or (eq? raw-a 'siege-tank-sieged)
                         (and (eq? (sc2-canonical-unit-sym raw-a) 'siege-tank)
                              (eq? (hash-ref a 'sieged #f) #t)))
                     az
                     (fl< (flabs (fl- az uz)) 1.2)
                     (fl<= (dist2d-fl ux uy (rec-x a 0.0) (rec-y a 0.0)) 10.0))
                (values (add1 c) (fl+ sx (rec-x a 0.0)) (fl+ sy (rec-y a 0.0)))
                (values c sx sy))))
        (cond
          [(= tcnt 0) (values #f #f)]
          [else
           (define tcx (fl/ tsx (exact->inexact tcnt)))
           (define tcy (fl/ tsy (exact->inexact tcnt)))
           (define-values (low-cnt low-sx low-sy high-breach? in-range-enemy?)
             (for/fold ([lc 0] [lsx 0.0] [lsy 0.0] [hb? #f] [ir? #f])
                       ([e (in-list (or enemy-units '()))]
                        #:when (and (hash? e)
                                    (rec-xy? e)
                                    (not (rec-snapshot? e))
                                    (not (memq (rec-canon-sym e) NON-COMBAT-IGNORE-SYMS))))
               (define ex0 (rec-x e 0.0))
               (define ey0 (rec-y e 0.0))
               (define ez (rec-z e))
               (define du (dist2d-fl ux uy ex0 ey0))
               (define dt (dist2d-fl tcx tcy ex0 ey0))
               (define e-fly? (rec-flying? e))
               (define same-hg? (and (not e-fly?) ez (fl< (flabs (fl- ez uz)) 1.2) (fl<= du 8.5)))
               (define low-gnd? (and (not e-fly?) ez (fl>= (fl- uz ez) 1.5) (fl<= dt 14.5)))
               (values (if low-gnd? (add1 lc) lc)
                       (if low-gnd? (fl+ lsx ex0) lsx)
                       (if low-gnd? (fl+ lsy ey0) lsy)
                       (or hb? same-hg?)
                       (or ir? (fl<= du (fl+ wr 0.25))))))
           (cond
             [(or (= low-cnt 0) high-breach? in-range-enemy?)
              (values #f #f)]
             [else
              (define ecx (fl/ low-sx (exact->inexact low-cnt)))
              (define ecy (fl/ low-sy (exact->inexact low-cnt)))
              (define dx (fl- ecx tcx))
              (define dy (fl- ecy tcy))
              (define dn (flmax 0.1 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
              (define fux (fl/ dx dn))
              (define fuy (fl/ dy dn))
              (define mw (if (combat-pos-ctx? pos-ctx) (combat-pos-ctx-map-w pos-ctx) 200.0))
              (define mh (if (combat-pos-ctx? pos-ctx) (combat-pos-ctx-map-h pos-ctx) 200.0))
              ;; Hold 1.2t behind our friendly sieged Tanks on high ground!
              (define hx (clamp-fl (fl- tcx (fl* 1.2 fux)) 4.0 (fl- mw 4.0)))
              (define hy (clamp-fl (fl- tcy (fl* 1.2 fuy)) 4.0 (fl- mh 4.0)))
              (values hx hy)])])])]))

;; =============================================================================
;; 4. Pre-Contact & In-Combat Lateral Concave Widening (Per-Cluster Axis)
;; =============================================================================
;; For ranged squads (`>= 4` units) approaching OR actively fighting (`3.5..16.5t`):
;;   - Uses per-cluster combat axis `(ecx, ecy, fwd-ux, fwd-uy, perp-ux, perp-uy)`
;;     so split-front squads each form an accurate concave facing their own clash.
;;   - Outside weapon range (`d-tgt > wr + 1.0`): natural (`2.2..6.0t`) or anti-splash
;;     (`3.0..8.5t`) concave fan-out.
;;   - Inside combat (`wr - 1.5 <= d-tgt <= wr + 1.0`): widens ONLY while unit is
;;     between shots (`weapon-cooldown > 0.1`) so ready shots are NEVER cancelled,
;;     stepping back-row units smoothly into an active concave arc!
;; Returns `(values ax ay)` or `(values #f #f)`.

(define (rec-weapon-cooldown u)
  (if (hash? u)
      (fl->safe (hash-ref u 'weapon-cooldown (hash-ref u 'weapon_cooldown 0.0)) 0.0)
      0.0))

(define (compute-lateral-concave-spread-pt pos-ctx u target-x target-y weapon-range
                                           #:in-combat-step? [in-combat-step? #f])
  (cond
    [(or (not (combat-pos-ctx? pos-ctx))
         (= (combat-pos-ctx-enemy-cnt pos-ctx) 0))
     (values #f #f)]
    [else
     (define uid (rec-id u))
     (define ex-meta (pos-ctx-extra pos-ctx))
     (define cl-ht (and (hash? ex-meta) (hash-ref ex-meta 'cluster-ranged-ht #f)))
     (define slot
       (or (and (hash? cl-ht) (hash-ref cl-ht uid #f))
           (hash-ref (combat-pos-ctx-ranged-slot-ht pos-ctx) uid #f)))
     (cond
       [(not (pair? slot)) (values #f #f)]
       [else
        (define blk-set (and (hash? ex-meta) (hash-ref ex-meta 'blocked-back-row-set #f)))
        (define blocked-back-row? (and (set? blk-set) (set-member? blk-set uid)))
        (define ux (rec-x u 0.0))
        (define uy (rec-y u 0.0))
        (define-values (ecx ecy fux fuy pux puy) (compute-local-cluster-axis pos-ctx ux uy))
        (define d-ec (dist2d-fl ux uy ecx ecy))
        (define ftx (fl->safe target-x ecx))
        (define fty (fl->safe target-y ecy))
        (define d-tgt (dist2d-fl ux uy ftx fty))
        (define wr (fl->safe weapon-range 5.0))
        (define wcd (rec-weapon-cooldown u))
        (define splash-near?
          (let ([spts (combat-pos-ctx-enemy-splash-pts pos-ctx)])
            (and (pair? spts)
                 (for/or ([sp (in-list spts)])
                   (fl<= (dist2d-fl ux uy (car sp) (cdr sp)) 18.0)))))
        (define outside-range? (fl> d-tgt (fl+ wr 1.0)))
        (define melee-engaged-near?
          (and outside-range?
               (friendly-melee-engaged-within? pos-ctx ux uy 14.0)))
        (define back-row-out-of-range?
          (and (or in-combat-step? blocked-back-row?)
               (not outside-range?)
               (fl> d-tgt (fl- wr 0.5)))) ; physics: back-row unit beyond wr - 0.5t steps laterally into range even when wcd = 0
        (define in-combat-between-shots?
          (and (or in-combat-step? blocked-back-row?)
               (not outside-range?)
               (or (and (fl> wcd 0.10)
                        (fl>= d-tgt (flmax 3.0 (fl- wr 1.5))))
                   back-row-out-of-range?)))
        (define min-ec-d (if (or in-combat-step? blocked-back-row?) 3.5 6.5))
        (cond
          [(or (fl< d-ec min-ec-d)
               (fl> d-ec 16.5)
               (and (not outside-range?) (not in-combat-between-shots?))
               ;; When friendly melee is actively engaged within 14t and no enemy splash
               ;; requires pre-fanning, release ranged units straight into weapon range!
               (and melee-engaged-near? (not splash-near?))
               (and (eq? (rec-canon-sym u) 'roach) (not splash-near?)))
           (values #f #f)]
          [else
           (define idx (car slot))
           (define tot (cdr slot))
           ;; Normalized slot `t` in `[-1.0, +1.0]`
           (define t (if (> tot 1)
                         (fl- (fl* 2.0 (fl/ (exact->inexact idx) (exact->inexact (- tot 1)))) 1.0)
                         0.0))
           ;; Wider anti-splash spread (`3.0..8.5t`) vs natural max-DPS concave (`2.2..6.0t`)
           (define half-span
             (if splash-near?
                 (clamp-fl (fl* 1.20 (exact->inexact (- tot 1))) 3.0 8.5)
                 (clamp-fl (fl* 0.82 (exact->inexact (- tot 1))) 2.2 6.0)))
           (define lat-target (fl* t half-span))
           (define cur-lat (fl+ (fl* (fl- ux ecx) pux) (fl* (fl- uy ecy) puy)))
           (define fire-standoff (flmax 3.0 (fl- wr 0.5))) ; physics: wr - 0.5t reliable firing envelope
           (define back-row-arc-step?
             (and (or in-combat-step? blocked-back-row?)
                  (fl> d-tgt (fl- wr 0.5)) ; physics: step onto circular firing arc when beyond wr - 0.5t
                  (fl<= d-ec (fl+ wr 3.0)))) ; physics: within 3.0t behind firing envelope
           (define arc-r
             (if splash-near?
                 (flmax 3.0 (fl- wr 0.25)) ; physics: maximize lateral arc radius under splash while staying inside wr
                 fire-standoff))
           (define eff-lat
             (if back-row-arc-step?
                 (let ([lat-cap (fl* (if splash-near? 0.90 0.85) arc-r)]) ; physics: circular arc chord cap keeping dist == arc-r < wr
                   (clamp-fl lat-target (fl- 0.0 lat-cap) lat-cap))
                 lat-target))
           (define lat-deadband (if (and in-combat-between-shots? (not back-row-arc-step?)) 1.5 1.0))
           (if (fl< (flabs (fl- cur-lat eff-lat)) lat-deadband)
               (values #f #f)
               (let* ([fwd-d
                       (if back-row-arc-step?
                           (flsqrt (flmax 1.0 (fl- (fl* arc-r arc-r) (fl* eff-lat eff-lat)))) ; physics: exact circular concave arc around enemy centroid
                           (let* ([standoff
                                   (cond
                                     [in-combat-between-shots?
                                      (flmax 3.5 (flmin (fl+ wr 0.25) (flmax fire-standoff d-ec)))]
                                     [melee-engaged-near?
                                      ;; Friendly melee engaged: step synchronously INTO weapon range (<= wr - 0.5)!
                                      fire-standoff]
                                     [else
                                      ;; Step forward into firing envelope instead of parking out of weapon range
                                      (flmax fire-standoff (fl- d-ec 2.5))])]
                                  ;; Outer wings curve forward into a concave arc (`1.4t` natural / `1.2t` splash)
                                  [arc-fwd (fl* (if splash-near? 1.2 1.4) (fl* t t))])
                             (fl- standoff arc-fwd)))]
                      [base-x (fl- ecx (fl* fwd-d fux))]
                      [base-y (fl- ecy (fl* fwd-d fuy))]
                      [ax (clamp-fl (fl+ base-x (fl* eff-lat pux))
                                    4.0 (fl- (combat-pos-ctx-map-w pos-ctx) 4.0))]
                      [ay (clamp-fl (fl+ base-y (fl* eff-lat puy))
                                    4.0 (fl- (combat-pos-ctx-map-h pos-ctx) 4.0))])
                 (values ax ay)))])])]))

;; Dedicated in-combat concave widening wrapper: ONLY widens ranged units that are
;; genuinely body-blocked in a back row behind >= 2 front-row allies (never scatters
;; clean single-row squads away from `'attack-unit` focus-fire coalescing!), stepping
;; laterally when out of weapon range (`d-tgt > wr`) OR between shots (`wcd > 0.10`).
(define (compute-in-combat-concave-step-pt pos-ctx u target-x target-y weapon-range)
  (cond
    [(or (not (combat-pos-ctx? pos-ctx))
         (not (hash? u)))
     (values #f #f)]
    [else
     (define ex-meta (pos-ctx-extra pos-ctx))
     (define blk-set (and (hash? ex-meta) (hash-ref ex-meta 'blocked-back-row-set #f)))
     (if (and (set? blk-set) (set-member? blk-set (rec-id u)))
         (compute-lateral-concave-spread-pt pos-ctx u target-x target-y weapon-range
                                            #:in-combat-step? #t)
         (values #f #f))]))

;; =============================================================================
;; 4b. Defensive Pre-Arc Crescent (`pre-arc-hold` / `regroup-stage`)
;; =============================================================================
;; Positions staging/defending combat units into a front-to-back concave crescent
;; around `(anchor-x, anchor-y)` facing `(facing-x, facing-y)` so incoming pushes
;; walk INTO a pre-built surround instead of our army clumping in a ball.
;; Returns `(values ax ay)` or `(values #f #f)` when already within `1.2t` of slot.

(define (compute-defensive-pre-arc-pt pos-ctx u
                                      #:anchor-x [anchor-x #f]
                                      #:anchor-y [anchor-y #f]
                                      #:facing-x [facing-x #f]
                                      #:facing-y [facing-y #f]
                                      #:arc-radius [arc-r 6.5]
                                      #:slot-index [slot-idx #f]
                                      #:slot-total [slot-tot #f]
                                      #:map-width [mw-arg #f]
                                      #:map-height [mh-arg #f]
                                      #:pathable? [pathable? #f]
                                      #:mining-frontier-anchor [mining-frontier-anchor #f]
                                      #:ally-ths [ally-ths '()]
                                      #:mineral-patches [mineral-patches '()])
  (cond
    [(not (and (hash? u) (rec-xy? u)))
     (values #f #f)]
    [else
     (define sym (rec-canon-sym u))
     (define uid (rec-id u))
     (define ux (rec-x u 0.0))
     (define uy (rec-y u 0.0))
     (define raw-fx
       (cond
         [(and (real? facing-x) (not (nan? facing-x)) (not (infinite? facing-x)))
          (exact->inexact facing-x)]
         [(and (combat-pos-ctx? pos-ctx) (> (combat-pos-ctx-enemy-cnt pos-ctx) 0))
          (combat-pos-ctx-enemy-cx pos-ctx)]
         [else #f]))
     (define raw-fy
       (cond
         [(and (real? facing-y) (not (nan? facing-y)) (not (infinite? facing-y)))
          (exact->inexact facing-y)]
         [(and (combat-pos-ctx? pos-ctx) (> (combat-pos-ctx-enemy-cnt pos-ctx) 0))
          (combat-pos-ctx-enemy-cy pos-ctx)]
         [else #f]))
     (define has-explicit-anchor-xy?
       (and (real? anchor-x) (not (nan? anchor-x)) (not (infinite? anchor-x))
            (real? anchor-y) (not (nan? anchor-y)) (not (infinite? anchor-y))))
     (define need-spine-lookup?
       (or (not has-explicit-anchor-xy?)
           (and (list? ally-ths) (>= (length ally-ths) 3)))) ; physics: >=3 bases required before home-depletion spine override can activate
     (define spine-pt
       (and need-spine-lookup?
            (or (compute-active-mining-spine-anchor
                 ally-ths (or raw-fx (fl+ ux 10.0)) (or raw-fy uy)
                 #:mineral-patches mineral-patches
                 #:explicit-anchor mining-frontier-anchor
                 #:fallback-pt #f)
                (let ([ex-m (pos-ctx-extra pos-ctx)])
                  (and (hash? ex-m) (hash-ref ex-m 'mining-spine-anchor #f))))))
     (define anchor-on-depleted-home?
       (and has-explicit-anchor-xy?
            spine-pt
            (list? ally-ths)
            (>= (length ally-ths) 3)
            (let* ([eax (exact->inexact anchor-x)]
                   [eay (exact->inexact anchor-y)]
                   [efx (or raw-fx (fl+ eax 10.0))]
                   [efy (or raw-fy eay)]
                   [valid-ths (filter rec-xy? ally-ths)]
                   [sorted-home
                    (sort valid-ths
                          (lambda (a b)
                            (fl> (dist2d-fl (rec-x a 0.0) (rec-y a 0.0) efx efy)
                                 (dist2d-fl (rec-x b 0.0) (rec-y b 0.0) efx efy))))]
                   [home-two (if (>= (length sorted-home) 2) (take sorted-home 2) sorted-home)])
              (and (fl> (dist2d-fl eax eay (car spine-pt) (cdr spine-pt)) 16.0)
                   (ormap (lambda (th)
                            (fl<= (dist2d-fl eax eay (rec-x th 0.0) (rec-y th 0.0)) 14.0))
                          home-two)))))
     (define ax0
       (cond
         [(and spine-pt (or (not has-explicit-anchor-xy?) anchor-on-depleted-home?))
          (car spine-pt)]
         [else (fl->safe anchor-x ux)]))
     (define ay0
       (cond
         [(and spine-pt (or (not has-explicit-anchor-xy?) anchor-on-depleted-home?))
          (cdr spine-pt)]
         [else (fl->safe anchor-y uy)]))
     (define fx0 (or raw-fx (fl+ ax0 10.0)))
     (define fy0 (or raw-fy ay0))
     (define dx (fl- fx0 ax0))
     (define dy (fl- fy0 ay0))
     (define dn (flmax 0.1 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
     (define fux (fl/ dx dn))
     (define fuy (fl/ dy dn))
     (define pux (fl- fuy))
     (define puy fux)
     (define mw (if (real? mw-arg)
                    (fl->safe mw-arg 200.0)
                    (if (combat-pos-ctx? pos-ctx) (combat-pos-ctx-map-w pos-ctx) 200.0)))
     (define mh (if (real? mh-arg)
                    (fl->safe mh-arg 200.0)
                    (if (combat-pos-ctx? pos-ctx) (combat-pos-ctx-map-h pos-ctx) 200.0)))
     (define slot-pair
       (cond
         [(and (exact-integer? slot-idx) (exact-integer? slot-tot) (> slot-tot 0))
          (cons (max 0 (min (- slot-tot 1) slot-idx)) slot-tot)]
         [(and (combat-pos-ctx? pos-ctx)
               (hash-ref (combat-pos-ctx-ranged-slot-ht pos-ctx) uid #f))
          => values]
         [else
          (cons (modulo (abs uid) 9) 9)]))
     (define idx (car slot-pair))
     (define tot (max 1 (cdr slot-pair)))
     (define t (if (> tot 1)
                   (fl- (fl* 2.0 (fl/ (exact->inexact idx) (exact->inexact (- tot 1)))) 1.0)
                   0.0))
     ;; Front-to-back depth layering along the defensive crescent:
     ;; melee/durable tank rim (`+1.5t`), ranged core (`0.0t`), casters/heavy rear (`-2.5t`)
     (define depth-offset
       (cond
         [(or (memq sym PROTOSS-FRONT-SYMS)
              (memq sym TERRAN-FRONT-SYMS)
              (memq sym ZERG-FRONT-SYMS))
          1.5]
         [(or (memq sym PROTOSS-CASTER-SYMS)
              (memq sym TERRAN-CASTER-SYMS)
              (memq sym ZERG-CASTER-SYMS)
              (memq sym PROTOSS-HEAVY-BACK-SYMS))
          -2.5]
         [else 0.0]))
     (define base-r (flmax 3.0 (fl->safe arc-r 6.5)))
     (define half-span (clamp-fl (fl* 0.85 (exact->inexact (max 3 tot))) 3.5 7.5))
     (define lat (fl* t half-span))
     ;; Wings curve forward (`+2.2t * t^2`) toward approaching enemy to form a true concave pocket
     (define fwd (fl+ (fl+ base-r depth-offset) (fl* 2.2 (fl* t t))))
     (define px (clamp-fl (fl+ ax0 (fl+ (fl* fwd fux) (fl* lat pux))) 4.0 (fl- mw 4.0)))
     (define py (clamp-fl (fl+ ay0 (fl+ (fl* fwd fuy) (fl* lat puy))) 4.0 (fl- mh 4.0)))
     (cond
       [(fl<= (dist2d-fl ux uy px py) 1.2)
        (values #f #f)]
       [(and (procedure? pathable?) (not (pathable? px py)))
        (values #f #f)]
       [else
        (values px py)])]))

;; Hoisted wing-batch sum for `compute-defensive-pre-arc-pt` when anchor/facing/slot-total
;; are invariant across a wing's units (zero per-unit anchor/spine/axis recomputation).
(define (compute-defensive-pre-arc-wing-sum pos-ctx w-us start-idx tot-n
                                            anchor-x anchor-y facing-x facing-y arc-r)
  (define has-explicit-anchor-xy?
    (and (real? anchor-x) (not (nan? anchor-x)) (not (infinite? anchor-x))
         (real? anchor-y) (not (nan? anchor-y)) (not (infinite? anchor-y))))
  (cond
    [(and has-explicit-anchor-xy?
          (exact-integer? start-idx)
          (exact-integer? tot-n)
          (> tot-n 0))
     (define ax0 (fl->safe anchor-x 0.0))
     (define ay0 (fl->safe anchor-y 0.0))
     (define raw-fx
       (cond
         [(and (real? facing-x) (not (nan? facing-x)) (not (infinite? facing-x)))
          (exact->inexact facing-x)]
         [(and (combat-pos-ctx? pos-ctx) (> (combat-pos-ctx-enemy-cnt pos-ctx) 0))
          (combat-pos-ctx-enemy-cx pos-ctx)]
         [else #f]))
     (define raw-fy
       (cond
         [(and (real? facing-y) (not (nan? facing-y)) (not (infinite? facing-y)))
          (exact->inexact facing-y)]
         [(and (combat-pos-ctx? pos-ctx) (> (combat-pos-ctx-enemy-cnt pos-ctx) 0))
          (combat-pos-ctx-enemy-cy pos-ctx)]
         [else #f]))
     (define fx0 (or raw-fx (fl+ ax0 10.0))) ; physics: 10.0t default forward vector when facing is absent
     (define fy0 (or raw-fy ay0))
     (define dx (fl- fx0 ax0))
     (define dy (fl- fy0 ay0))
     (define dn (flmax 0.1 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
     (define fux (fl/ dx dn))
     (define fuy (fl/ dy dn))
     (define pux (fl- fuy))
     (define puy fux)
     (define mw (if (combat-pos-ctx? pos-ctx) (combat-pos-ctx-map-w pos-ctx) 200.0))
     (define mh (if (combat-pos-ctx? pos-ctx) (combat-pos-ctx-map-h pos-ctx) 200.0))
     (define mw-hi (fl- mw 4.0)) ; physics: 4.0t playable map edge inset
     (define mh-hi (fl- mh 4.0)) ; physics: 4.0t playable map edge inset
     (define tot (max 1 tot-n))
     (define inv-tot-m1 (if (> tot 1) (fl/ 1.0 (exact->inexact (- tot 1))) 0.0))
     (define base-r (flmax 3.0 (fl->safe arc-r 6.5))) ; physics: >=3.0t minimum defensive crescent radius
     (define half-span (clamp-fl (fl* 0.85 (exact->inexact (max 3 tot))) 3.5 7.5)) ; physics: 3.5..7.5t half-span
     (for/fold ([sx0 0.0] [sy0 0.0] [cnt 0])
               ([u (in-list w-us)] [k (in-naturals start-idx)])
       (if (not (and (hash? u) (rec-xy? u)))
           (values sx0 sy0 cnt)
           (let* ([sym (rec-canon-sym u)]
                  [ux (rec-x u 0.0)]
                  [uy (rec-y u 0.0)]
                  [idx (max 0 (min (- tot 1) k))]
                  [t (if (> tot 1)
                         (fl- (fl* 2.0 (fl* (exact->inexact idx) inv-tot-m1)) 1.0)
                         0.0)]
                  [depth-offset
                   (cond
                     [(or (memq sym PROTOSS-FRONT-SYMS)
                          (memq sym TERRAN-FRONT-SYMS)
                          (memq sym ZERG-FRONT-SYMS))
                      1.5]
                     [(or (memq sym PROTOSS-CASTER-SYMS)
                          (memq sym TERRAN-CASTER-SYMS)
                          (memq sym ZERG-CASTER-SYMS)
                          (memq sym PROTOSS-HEAVY-BACK-SYMS))
                      -2.5]
                     [else 0.0])]
                  [lat (fl* t half-span)]
                  [fwd (fl+ (fl+ base-r depth-offset) (fl* 2.2 (fl* t t)))]
                  [px (clamp-fl (fl+ ax0 (fl+ (fl* fwd fux) (fl* lat pux))) 4.0 mw-hi)]
                  [py (clamp-fl (fl+ ay0 (fl+ (fl* fwd fuy) (fl* lat puy))) 4.0 mh-hi)])
             (if (fl<= (dist2d-fl ux uy px py) 1.2) ; physics: 1.2t arrival tolerance
                 (values sx0 sy0 cnt)
                 (values (fl+ sx0 px) (fl+ sy0 py) (+ cnt 1))))))]
    [else
     (for/fold ([sx0 0.0] [sy0 0.0] [cnt 0])
               ([u (in-list w-us)] [k (in-naturals start-idx)])
       (define-values (px0 py0)
         (compute-defensive-pre-arc-pt pos-ctx u
                                       #:anchor-x anchor-x
                                       #:anchor-y anchor-y
                                       #:facing-x facing-x
                                       #:facing-y facing-y
                                       #:arc-radius arc-r
                                       #:slot-index k
                                       #:slot-total tot-n))
       (if (and px0 py0)
           (values (fl+ sx0 px0) (fl+ sy0 py0) (+ cnt 1))
           (values sx0 sy0 cnt)))]))

;; =============================================================================
;; 5. Blind-Uphill Retreat & Multi-Race High-Ground Vision Dispatcher (`#1481`)
;; =============================================================================
;; Prevents ground squads from standing blindly at the base of a ramp/cliff taking
;; unseen high-ground fire (`0` visible in-range attackers while taking HP/shield
;; damage or facing uphill elevation `uphill-z - uz >= 1.5`). Returns `(values rx ry)`
;; `retreat-dist` (default `4.5t`) back away from the cliff/uphill axis, or `(values #f #f)`
;; whenever the unit is flying, not under unseen uphill fire, or already sees an in-range target.

(define (rec-total-ehp u)
  (if (hash? u)
      (fl+ (fl->safe (hash-ref u 'hp (hash-ref u 'health 0.0)) 0.0)
           (fl->safe (hash-ref u 'shields (hash-ref u 'shield 0.0)) 0.0))
      0.0))

(define (rec-flying? u)
  (and (hash? u)
       (or (eq? (hash-ref u 'flying? #f) #t)
           (eq? (hash-ref u 'flying #f) #t)
           (eq? (hash-ref u 'is-flying #f) #t))))

(define (rec-energy u)
  (if (hash? u)
      (fl->safe (hash-ref u 'energy 0.0) 0.0)
      0.0))

;; Loop 65C (`#1874`/`#1875`): Detect Stimpack-buffed Marines/Marauders (`'stimpack`,
;; `'stimpack-marauder`, buff IDs `27`/`24`) so self-inflicted Stim HP loss NEVER
;; triggers blind-uphill retreat!
(define (rec-stimmed? u)
  (and (hash? u)
       (or (eq? (hash-ref u 'stimpack? #f) #t)
           (eq? (hash-ref u 'stimmed? #f) #t)
           (let ([has-stim?
                  (lambda (xs)
                    (and (list? xs)
                         (ormap (lambda (b)
                                  (or (eq? b 'stimpack)
                                      (eq? b 'stimpack-marauder)
                                      (eq? b 'stim)
                                      (eqv? b 27)
                                      (eqv? b 24)))
                                xs)))])
             (or (has-stim? (hash-ref u 'buffs #f))
                 (has-stim? (hash-ref u 'buff-ids #f)))))))

(define (compute-blind-uphill-retreat-pt pos-ctx u
                                         #:prev-hp [prev-hp #f]
                                         #:under-fire? [under-fire? #f]
                                         #:enemy-units [enemy-units '()]
                                         #:uphill-target-x [uphill-tx #f]
                                         #:uphill-target-y [uphill-ty #f]
                                         #:uphill-z [uphill-z #f]
                                         #:weapon-range [weapon-range 5.5]
                                         #:retreat-dist [retreat-dist 4.5]
                                         #:map-width [mw-arg #f]
                                         #:map-height [mh-arg #f])
  (cond
    [(or (not (hash? u))
         (rec-flying? u)
         (rec-stimmed? u))
     (values #f #f)]
    [else
     (define cur-ehp (rec-total-ehp u))
     (define took-damage?
       (or (and under-fire? #t)
           (and (real? prev-hp) (fl< cur-ehp (fl- (fl->safe prev-hp cur-ehp) 0.5)))))
     (define uz (rec-z u))
     (define uphill-gap?
       (and uz (real? uphill-z) (fl>= (fl- (fl->safe uphill-z uz) uz) 1.5)))
     (cond
       ;; Loop 65C (`#1874`/`#1875`): STRICT `(and took-damage? uphill-gap?)` - NEVER fire on flat ground!
       [(not (and took-damage? uphill-gap?))
        (values #f #f)]
       [else
        (define ux (rec-x u 0.0))
        (define uy (rec-y u 0.0))
        (define wr (fl->safe weapon-range 5.5))
        ;; Loop 65D (`#1891`/`#1892`): Widen visible-enemy sightline scan to `>= 16.5t`
        ;; and reject distant uphill hints `> 16.0t` away!
        (define scan-r (flmax 16.5 (fl+ wr 3.0)))
        (define uphill-hint-too-far?
          (and (real? uphill-tx)
               (real? uphill-ty)
               (fl> (dist2d-fl ux uy (fl->safe uphill-tx ux) (fl->safe uphill-ty uy)) 16.0)))
        ;; If ANY visible non-snapshot enemy is already within firing sightline, fight - NEVER pull back!
        (define visible-in-range?
          (for/or ([e (in-list (if (list? enemy-units) enemy-units '()))])
            (and (rec-xy? e)
                 (not (rec-snapshot? e))
                 (not (memq (rec-canon-sym e) NON-COMBAT-IGNORE-SYMS))
                 (fl<= (dist2d-fl ux uy (rec-x e 0.0) (rec-y e 0.0)) scan-r))))
        (cond
          [(or visible-in-range? uphill-hint-too-far?) (values #f #f)]
          [else
           (define mw (if (real? mw-arg)
                          (fl->safe mw-arg 200.0)
                          (if (combat-pos-ctx? pos-ctx) (combat-pos-ctx-map-w pos-ctx) 200.0)))
           (define mh (if (real? mh-arg)
                          (fl->safe mh-arg 200.0)
                          (if (combat-pos-ctx? pos-ctx) (combat-pos-ctx-map-h pos-ctx) 200.0)))
           (define-values (back-ux back-uy)
             (cond
               [(and (real? uphill-tx) (real? uphill-ty))
                (define dx (fl- ux (fl->safe uphill-tx ux)))
                (define dy (fl- uy (fl->safe uphill-ty uy)))
                (define dn (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))
                (if (fl> dn 0.05)
                    (values (fl/ dx dn) (fl/ dy dn))
                    (if (combat-pos-ctx? pos-ctx)
                        (values (fl- (combat-pos-ctx-fwd-ux pos-ctx))
                                (fl- (combat-pos-ctx-fwd-uy pos-ctx)))
                        (values -1.0 0.0)))]
               [(combat-pos-ctx? pos-ctx)
                (values (fl- (combat-pos-ctx-fwd-ux pos-ctx))
                        (fl- (combat-pos-ctx-fwd-uy pos-ctx)))]
               [else
                (values -1.0 0.0)]))
           (define rdist (flmax 2.5 (fl->safe retreat-dist 4.5)))
           (define rx (clamp-fl (fl+ ux (fl* rdist back-ux)) 4.0 (fl- mw 4.0)))
           (define ry (clamp-fl (fl+ uy (fl* rdist back-uy)) 4.0 (fl- mh 4.0)))
           (values rx ry)])])]))

;; Multi-race High-Ground Vision Dispatcher (Loop 65C `#1874`/`#1875` - dedicated vision units ONLY):
;;   - Protoss: cliff-edge `observer` / `observer-siege-mode`, or Sentry `hallucination-phoenix` (154, >= 75E)
;;   - Terran : cliff-edge `viking-fighter` / `raven`, or OC `scanner-sweep` (399, >= 50E)
;;   - Zerg   : cliff-edge `changeling*` / `overlord` / `overseer`
;; NEVER leases transports/harassers/combat air (`warp-prism`, `medivac`, `oracle`, `phoenix`, `banshee`, `mutalisk`).
;; Keeps air spotters perched at a safe cliff-edge standoff (`4.0t`, pushed to `7.0t` if visible AA sits nearby).
(define HIGH-GROUND-AA-THREAT-SYMS
  '(marine ghost thor thor-ap viking-fighter cyclone missile-turret widow-mine widow-mine-burrowed
    stalker phoenix archon void-ray tempest carrier photon-cannon sentry
    hydralisk queen mutalisk corruptor spore-crawler))

(define (spotter-rank-for-race race sym)
  (case race
    [(Protoss protoss)
     (cond [(memq sym '(observer observer-siege-mode)) 1]
           [else #f])]
    [(Terran terran)
     (cond [(memq sym '(viking viking-fighter)) 1]
           [(eq? sym 'raven) 2]
           [else #f])]
    [(Zerg zerg)
     (cond [(memq sym '(changeling changeling-zealot changeling-marine changeling-marine-shield
                        changeling-zergling changeling-zergling-wings)) 1]
           [(eq? sym 'overlord) 2]
           [(memq sym '(overseer overseer-siege-mode)) 3]
           [else #f])]
    [else #f]))

(define (plan-high-ground-vision-actions race ally-units ally-buildings enemy-units
                                         #:uphill-x uphill-x
                                         #:uphill-y uphill-y
                                         #:uphill-z [uphill-z #f]
                                         #:home-x [home-x 32.5]
                                         #:home-y [home-y 32.5]
                                         #:map-width [map-w 200.0]
                                         #:map-height [map-h 200.0]
                                         #:uphill-reserve-oc-tag [uphill-reserve-oc-tag #f]
                                         #:loop [cur-loop #f]
                                         #:avail-min [avail-min 0]
                                         #:last-tactical-scan-loop [last-tactical-scan-loop -9999]
                                         #:active-cloak-threat? [active-cloak-threat? #f])
  (define ux (fl->safe uphill-x 64.0))
  (define uy (fl->safe uphill-y 64.0))
  (define hx (fl->safe home-x 32.5))
  (define hy (fl->safe home-y 32.5))
  (define mw (fl->safe map-w 200.0))
  (define mh (fl->safe map-h 200.0))
  (define dx (fl- hx ux))
  (define dy (fl- hy uy))
  (define dn (flmax 0.1 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
  (define back-x (fl/ dx dn))
  (define back-y (fl/ dy dn))
  (define aa-near?
    (for/or ([e (in-list (if (list? enemy-units) enemy-units '()))])
      (and (rec-xy? e)
           (not (rec-snapshot? e))
           (memq (rec-canon-sym e) HIGH-GROUND-AA-THREAT-SYMS)
           (fl<= (dist2d-fl ux uy (rec-x e 0.0) (rec-y e 0.0)) 8.0))))
  (define perch-standoff (if aa-near? 7.0 4.0))
  (define perch-x (clamp-fl (fl+ ux (fl* perch-standoff back-x)) 4.0 (fl- mw 4.0)))
  (define perch-y (clamp-fl (fl+ uy (fl* perch-standoff back-y)) 4.0 (fl- mh 4.0)))
  ;; Already have a friendly air spotter perched cleanly within vision range (`<= 8.5t`)?
  (define-values (best-spotter best-score)
    (for/fold ([bs #f] [bsc +inf.0]) ([a (in-list (if (list? ally-units) ally-units '()))])
      (define rk (and (rec-xy? a) (> (rec-id a) 0) (spotter-rank-for-race race (rec-canon-sym a))))
      (if rk
          (let ([d (dist2d-fl (rec-x a 0.0) (rec-y a 0.0) ux uy)])
            (if (fl<= d 36.0)
                (let ([sc (fl+ (fl* 8.0 (exact->inexact rk)) d)])
                  (if (fl< sc bsc) (values a sc) (values bs bsc)))
                (values bs bsc)))
          (values bs bsc))))
  (cond
    [best-spotter
     (define sid (rec-id best-spotter))
     (define d-perch (dist2d-fl (rec-x best-spotter 0.0) (rec-y best-spotter 0.0) perch-x perch-y))
     (if (fl> d-perch 1.5)
         (list (list 'move sid perch-x perch-y))
         '())]
    [else
     ;; No mobile spotter within 36t -> race-specific ability vision fallback!
     (case race
       [(Protoss protoss)
        (define ready-sentry
          (for/or ([a (in-list (if (list? ally-units) ally-units '()))])
            (and (hash? a)
                 (> (rec-id a) 0)
                 (eq? (rec-canon-sym a) 'sentry)
                 (fl>= (rec-energy a) 75.0)
                 a)))
        (if ready-sentry
            (list (list 'cast-spell (rec-id ready-sentry) 'hallucination-oracle))
            '())]
       [(Terran terran)
        ;; W52-P1-4: Enforce MULE-first OC budget on non-cloak uphill tactical Scans
        ;; while keeping active cloaked/burrowed threats immediate at >= 50.0e.
        (define active-cloak-near?
          (or (and active-cloak-threat? #t)
              (for/or ([e (in-list (if (list? enemy-units) enemy-units '()))])
                (and (hash? e)
                     (rec-xy? e)
                     (not (rec-snapshot? e))
                     (not (memq (rec-canon-sym e) '(creep-tumor creep-tumor-burrowed creep-tumor-queen larva)))
                     (or (eqv? (hash-ref e 'cloak 0) 1)
                         (eq? (hash-ref e 'cloaked? #f) #t)
                         (eq? (hash-ref e 'burrowed #f) #t)
                         (eq? (hash-ref e 'burrowed? #f) #t)
                         (eq? (hash-ref e 'is-burrowed #f) #t))
                     (not (eq? (hash-ref e 'detected? #f) #t))
                     (fl<= (dist2d-fl ux uy (rec-x e 0.0) (rec-y e 0.0)) 14.0))))) ; physics: <=14.0t uphill cloaked threat radius
        (define ready-ocs
          (sort
           (for/fold ([acc '()]) ([b (in-list (if (list? ally-buildings) ally-buildings '()))])
             (if (and (hash? b)
                      (> (rec-id b) 0)
                      (eq? (rec-canon-sym b) 'orbital-command)
                      (fl>= (fl->safe (hash-ref b 'build-progress (hash-ref b 'progress 1.0)) 1.0) 0.999) ; physics: completed OC
                      (fl>= (rec-energy b) 50.0)) ; sc2-constant: 50.0e Scanner Sweep cost
                 (cons b acc)
                 acc))
           fl> #:key rec-energy))
        (define non-cloak-cd-ok?
          (or (not (exact-integer? cur-loop))
              (not (exact-integer? last-tactical-scan-loop))
              (< cur-loop last-tactical-scan-loop)
              (>= (- cur-loop last-tactical-scan-loop) 672))) ; pro-data: >=30.0s (672f) non-cloak uphill tactical scan cooldown
        (define ready-oc
          (cond
            [(null? ready-ocs) #f]
            [active-cloak-near?
             ;; Immediate emergency scan against active cloaked/burrowed threat; prefer reserve OC if >= 50e
             (or (and (exact-integer? uphill-reserve-oc-tag)
                      (findf (lambda (b) (= (rec-id b) uphill-reserve-oc-tag)) ready-ocs))
                 (car ready-ocs))]
            [(not non-cloak-cd-ok?) #f]
            [else
             ;; Non-cloak uphill tactical scan: require EITHER (a) designated reserve OC >= 100e,
             ;; OR (b) >= 3 ready OCs + (>= 12:00 / >= 1500M / >= 150e overflow) while preserving >= 50e!
             (define oc-cnt (length ready-ocs))
             (define late-or-rich?
               (or (and (exact-integer? cur-loop) (>= cur-loop 16128)) ; pro-data: >=12:00 (16128f) late-game scan unlock
                   (and (real? avail-min) (>= avail-min 1500)))) ; physics: >=1500M surplus mineral bank unlock
             (or (and (exact-integer? uphill-reserve-oc-tag)
                      (findf (lambda (b)
                               (and (= (rec-id b) uphill-reserve-oc-tag)
                                    (fl>= (rec-energy b) 100.0))) ; sc2-constant: 100.0e reserve OC preserves 50e emergency scan
                             ready-ocs))
                 (and (>= oc-cnt 3) ; physics: >=3 active OCs before non-reserve tactical uphill scans
                      (findf (lambda (b)
                               (define en (rec-energy b))
                               (and (fl>= en 100.0) ; sc2-constant: >=100.0e leaves 50e reserve after scan
                                    (or late-or-rich?
                                        (fl>= en 150.0)))) ; physics: >=150.0e OC overflow unlocks tactical scan
                             ready-ocs)))]))
        (if ready-oc
            (list (list 'cast-spell (rec-id ready-oc) 'scanner-sweep ux uy))
            '())]
       [else '()])]))


;; =============================================================================
;; 6. Pre-Contact Splash Micro-Arc (`<= 11.0t`, `3.0t` `attack-pos` slots, Marauders in front)
;; =============================================================================
(define (compute-pre-contact-splash-arc-pt pos-ctx u target-x target-y weapon-range)
  (cond
    [(or (not (combat-pos-ctx? pos-ctx))
         (= (combat-pos-ctx-enemy-cnt pos-ctx) 0)
         (null? (combat-pos-ctx-enemy-splash-pts pos-ctx)))
     (values #f #f)]
    [else
     (define sym (rec-canon-sym u))
     (define uid (rec-id u))
     (define ex-meta (pos-ctx-extra pos-ctx))
     (define slot-ht (and (hash? ex-meta) (hash-ref ex-meta 'light-splash-slot-ht #f)))
     (define slot (and (hash? slot-ht) (hash-ref slot-ht uid #f)))
     (cond
       [(or (not (memq sym '(marine marauder zergling zealot stalker adept hydralisk roach ravager immortal reaper ghost sentry)))
            (not (pair? slot)))
        (values #f #f)]
       [else
        (define ux (rec-x u 0.0))
        (define uy (rec-y u 0.0))
        (define min-splash-d
          (for/fold ([md 9999.0]) ([sp (in-list (combat-pos-ctx-enemy-splash-pts pos-ctx))])
            (flmin md (dist2d-fl ux uy (car sp) (cdr sp)))))
        (define-values (ecx ecy fux fuy pux puy) (compute-local-cluster-axis pos-ctx ux uy))
        (define ftx (fl->safe target-x ecx))
        (define fty (fl->safe target-y ecy))
        (define d-tgt (dist2d-fl ux uy ftx fty))
        (define wr (fl->safe weapon-range 5.0))
        (define wcd (if (hash? u) (fl->safe (hash-ref u 'weapon-cooldown (hash-ref u 'weapon_cooldown 0.0)) 0.0) 0.0))
        (define ready-in-range? (and (fl<= d-tgt (fl+ wr 0.25)) (fl<= wcd 0.08)))
        (cond
          [(or (fl> min-splash-d 15.5) ; physics: 9..15.5t pre-contact anti-splash pre-split horizon
               (fl< min-splash-d 4.2)
               ready-in-range?)
           (values #f #f)]
          [else
           (define idx (car slot))
           (define tot (max 1 (cdr slot)))
           (define mid (fl* 0.5 (exact->inexact (- tot 1))))
           ;; >= 2.4t spacing per slot along perpendicular axis + checkerboard depth behind Marauders/Hellbats
           (define lat-target (clamp-fl (fl* 2.4 (fl- (exact->inexact idx) mid)) -12.0 12.0))
           (define cur-lat (fl+ (fl* (fl- ux ecx) pux) (fl* (fl- uy ecy) puy)))
           (if (fl< (flabs (fl- cur-lat lat-target)) 1.1)
               (values #f #f)
               (let* ([has-t-front? (and (memq sym '(marine ghost reaper))
                                         (>= (combat-pos-ctx-t-front-cnt pos-ctx) 1))]
                      [anchor-x (if has-t-front?
                                    (fl- (combat-pos-ctx-t-front-cx pos-ctx) (fl* 1.6 fux))
                                    (fl- ecx (fl* (flmax (fl+ wr 1.0) (fl- min-splash-d 1.0)) fux)))]
                      [anchor-y (if has-t-front?
                                    (fl- (combat-pos-ctx-t-front-cy pos-ctx) (fl* 1.6 fuy))
                                    (fl- ecy (fl* (flmax (fl+ wr 1.0) (fl- min-splash-d 1.0)) fuy)))]
                      [depth-stagger (if (odd? idx) -1.5 0.0)]
                      [ax (clamp-fl (fl+ anchor-x (fl+ (fl* depth-stagger fux) (fl* lat-target pux)))
                                    4.0 (fl- (combat-pos-ctx-map-w pos-ctx) 4.0))]
                      [ay (clamp-fl (fl+ anchor-y (fl+ (fl* depth-stagger fuy) (fl* lat-target puy)))
                                    4.0 (fl- (combat-pos-ctx-map-h pos-ctx) 4.0))])
                 (values ax ay)))])])]))

;; =============================================================================
;; 7. 2-Corridor Ling-Bane Flank Split (`>= 24` supply -> `65%` primary / `35%` `>= 60 deg` flank)
;; =============================================================================
(define (compute-ling-bane-two-corridor-flank-pt pos-ctx u enemy-units
                                                 #:pathable? [pathable? #f])
  (cond
    [(or (not (combat-pos-ctx? pos-ctx))
         (= (combat-pos-ctx-enemy-cnt pos-ctx) 0))
     (values #f #f #f)]
    [else
     (define sym (rec-canon-sym u))
     (define uid (rec-id u))
     (define ex-meta (pos-ctx-extra pos-ctx))
     (define lb-sup (if (hash? ex-meta) (hash-ref ex-meta 'ling-bane-supply 0.0) 0.0))
     (define slot-ht (and (hash? ex-meta) (hash-ref ex-meta 'ling-bane-slot-ht #f)))
     (define slot (and (hash? slot-ht) (hash-ref slot-ht uid #f)))
     (cond
       [(or (not (memq sym '(zergling baneling)))
            (fl< lb-sup 8.0) ; pro-data: >=8.0 supply (>=16 Ling/Bane) unlocks 2-corridor flank
            (not (pair? slot)))
        (values #f #f #f)]
       [else
        (define ux (rec-x u 0.0))
        (define uy (rec-y u 0.0))
        (define ecx (combat-pos-ctx-enemy-cx pos-ctx))
        (define ecy (combat-pos-ctx-enemy-cy pos-ctx))
        (define d-ec (dist2d-fl ux uy ecx ecy))
        (define close-interceptor?
          (for/or ([e (in-list (or enemy-units '()))]
                   #:when (and (rec-xy? e) (not (rec-snapshot? e))))
            (fl<= (dist2d-fl ux uy (rec-x e 9999.0) (rec-y e 9999.0)) 4.8)))
        (cond
          [(or (fl< d-ec 6.5) (fl> d-ec 18.5) close-interceptor?)
           (values #f #f #f)]
          [else
           (define idx (car slot))
           (define tot (max 1 (cdr slot)))
           (define split-idx (max 1 (inexact->exact (round (* 0.65 tot)))))
           ;; Approach vector FROM enemy TO our army `(-fwd-ux, -fwd-uy)`
           (define bax (fl- (combat-pos-ctx-fwd-ux pos-ctx)))
           (define bay (fl- (combat-pos-ctx-fwd-uy pos-ctx)))
           (define mw (combat-pos-ctx-map-w pos-ctx))
           (define mh (combat-pos-ctx-map-h pos-ctx))
           (define r-approach (flmax 5.5 (fl- d-ec 2.5)))
           (define (pt-at-deg deg)
             (define rad (fl* deg (fl/ pi 180.0)))
             (define ca (flcos rad))
             (define sa (flsin rad))
             (define rx (fl- (fl* bax ca) (fl* bay sa)))
             (define ry (fl+ (fl* bax sa) (fl* bay ca)))
             (cons (clamp-fl (fl+ ecx (fl* r-approach rx)) 4.0 (fl- mw 4.0))
                   (clamp-fl (fl+ ecy (fl* r-approach ry)) 4.0 (fl- mh 4.0))))
           (define (ok-pt? pt)
             (or (not (procedure? pathable?))
                 (pathable? (car pt) (cdr pt))))
           ;; Primary 65% corridor at -15 deg; Secondary 35% flank at +55 deg (70 deg separation >= 60 deg!)
           ;; or -75 deg if +55 deg is blocked by terrain/walls.
           (define chosen-pt
             (if (< idx split-idx)
                 (let ([p0 (pt-at-deg -15.0)])
                   (and (ok-pt? p0) p0))
                 (let ([f1 (pt-at-deg 55.0)]
                       [f2 (pt-at-deg -75.0)])
                   (cond
                     [(ok-pt? f1) f1]
                     [(ok-pt? f2) f2]
                     [else #f]))))
           (if chosen-pt
               (values (car chosen-pt) (cdr chosen-pt) #f)
               (values #f #f #f))])])]))

;; =============================================================================
;; 8. General Fractional Siege Leapfrog Controller (Siege Tanks `2/3` & Lurkers `1/2`)
;; =============================================================================
;; Returns a hash mapping `unit-tag -> directive`:
;;   - `'hold-sieged`                 : stay sieged/burrowed (or siege/burrow now to cover!)
;;   - `'unsiege`                     : unsiege/unburrow rear unit on cadence while front covers
;;   - `(cons 'step-forward (cons x y))` : mobile rear unit steps `+step-dist` ahead of front anchor
(define (plan-fractional-siege-leapfrog
         units target-x target-y frame
         #:sieged-pred sieged-pred
         #:in-range-pred [in-range-pred #f]
         #:oor-frames-fn [oor-frames-fn #f]
         #:min-oor-frames [min-oor-frames 0]
         #:min-standoff-dist [min-standoff-d 10.2]
         #:anchor-fraction [anchor-fraction (/ 2.0 3.0)]
         #:step-dist [step-dist 4.5]
         #:min-leapfrog-dist [min-lf-d 10.0]
         #:max-leapfrog-dist [max-lf-d 26.0]
         #:cadence-frames [cadence-frames (SC2-SECONDS->FRAMES 3.2)]
         #:defending-home? [defending-home? #f]
         #:outnumbered? [outnumbered? #f]
         #:map-width [map-w 200.0]
         #:map-height [map-h 200.0]
         #:state-ht [state-ht #f])
  (define valid
    (filter (lambda (u) (and (hash? u) (> (rec-id u) 0) (rec-xy? u)))
            (or units '())))
  (define n (length valid))
  (cond
    [(or (< n 2) defending-home? outnumbered?)
     (hasheqv)]
    [else
     (define mw (flmax 64.0 (fl->safe map-w 200.0)))
     (define mh (flmax 64.0 (fl->safe map-h 200.0)))
     (define ftx (fl->safe target-x 100.0))
     (define fty (fl->safe target-y 100.0))
     (define nf (exact->inexact n))
     (define gcx (fl/ (for/fold ([s 0.0]) ([u (in-list valid)]) (fl+ s (rec-x u ftx))) nf))
     (define gcy (fl/ (for/fold ([s 0.0]) ([u (in-list valid)]) (fl+ s (rec-y u fty))) nf))
     ;; Require cohesive local siege battery (filter stragglers > 20t from centroid)
     (define local-units
       (filter (lambda (u) (fl<= (dist2d-fl (rec-x u gcx) (rec-y u gcy) gcx gcy) 20.0)) valid))
     (define ln (length local-units))
     (define d-group (dist2d-fl gcx gcy ftx fty))
     (define any-oor?
       (and (procedure? in-range-pred)
            (ormap (lambda (u) (not (in-range-pred u))) local-units)))
     (cond
       [(or (< ln 2)
            (and (not any-oor?) (fl< d-group (exact->inexact min-lf-d)))
            (fl> d-group (exact->inexact max-lf-d)))
        (hasheqv)]
       [else
        (define dx (fl- ftx gcx))
        (define dy (fl- fty gcy))
        (define dn (flmax 0.1 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
        (define fux (fl/ dx dn))
        (define fuy (fl/ dy dn))
        (define pux (fl- fuy))
        (define puy fux)
        (define (u-proj u)
          (fl+ (fl* (fl- (rec-x u gcx) gcx) fux)
               (fl* (fl- (rec-y u gcy) gcy) fuy)))
        ;; Sort from rearmost (smallest projection) to forwardmost (largest projection)
        (define sorted-rear-first
          (sort local-units
                (lambda (a b)
                  (define pa (u-proj a))
                  (define pb (u-proj b))
                  (if (fl= pa pb) (< (rec-id a) (rec-id b)) (fl< pa pb)))))
        (define raw-anchors (inexact->exact (ceiling (* (exact->inexact anchor-fraction) ln))))
        (define anchor-cnt
          (if (= ln 2)
              1
              (max 1 (min (- ln 1) raw-anchors))))
        (define mover-cnt (max 1 (- ln anchor-cnt)))
        (define movers (take sorted-rear-first mover-cnt))
        (define anchors (drop sorted-rear-first mover-cnt))
        (define sieged-total
          (for/sum ([u (in-list local-units)])
            (if (sieged-pred u) 1 0)))
        (define front-anchor-proj
          (for/fold ([mp -9999.0]) ([a (in-list anchors)])
            (flmax mp (u-proj a))))
        (define cad (max 16 (if (exact-integer? cadence-frames) cadence-frames 72)))
        (define unsiege-ready?
          (if (hash? state-ht)
              (let ([last-f (hash-ref state-ht 'last-leapfrog-unsiege-frame -9999)])
                (or (< frame last-f) (>= (- frame last-f) cad)))
              #t))
        (define out (make-hasheqv))
        (for ([a (in-list anchors)])
          (hash-set! out (rec-id a) 'hold-sieged))
        (define fstep (exact->inexact step-dist))
        (define max-safe-proj (fl- dn (exact->inexact min-standoff-d)))
        (define stamped-unsiege? #f)
        (for ([m (in-list movers)])
          (define mid (rec-id m))
          (define mx (rec-x m gcx))
          (define my (rec-y m gcy))
          (define mproj (u-proj m))
          (define mlat (fl+ (fl* (fl- mx gcx) pux) (fl* (fl- my gcy) puy)))
          (define raw-tgt-proj (fl+ front-anchor-proj fstep))
          (define tgt-proj
            (if (fl> raw-tgt-proj max-safe-proj)
                (flmax (fl+ mproj 1.5) max-safe-proj)
                raw-tgt-proj))
          (define lx (clamp-fl (fl+ gcx (fl+ (fl* tgt-proj fux) (fl* mlat pux))) 4.0 (fl- mw 4.0)))
          (define ly (clamp-fl (fl+ gcy (fl+ (fl* tgt-proj fuy) (fl* mlat puy))) 4.0 (fl- mh 4.0)))
          (define m-in-range? (and (procedure? in-range-pred) (in-range-pred m)))
          (define m-oor-ok?
            (or (<= min-oor-frames 0)
                (not (procedure? oor-frames-fn))
                (>= (oor-frames-fn m) min-oor-frames)))
          (cond
            [(sieged-pred m)
             ;; Only unsiege rear out-of-range movers once >= anchor-cnt cover units remain sieged,
             ;; the rear unit has had 0 targets in range for >= min-oor-frames, and cadence permits!
             (if (and (not m-in-range?)
                      m-oor-ok?
                      (>= sieged-total anchor-cnt)
                      unsiege-ready?)
                 (begin
                   (when (and (hash? state-ht) (not stamped-unsiege?))
                     (set! stamped-unsiege? #t)
                     (hash-set! state-ht 'last-leapfrog-unsiege-frame frame))
                   (hash-set! out mid 'unsiege))
                 (hash-set! out mid 'hold-sieged))]
            [else
             ;; Mobile mover advances to (lx, ly) ONLY when >= anchor-cnt front cover units are already sieged!
             (if (and (>= sieged-total anchor-cnt)
                      (or (not m-in-range?)
                          (fl< mproj (fl- front-anchor-proj 1.2))))
                 (hash-set! out mid (cons 'step-forward (cons lx ly)))
                 (hash-set! out mid 'hold-sieged))]))
        out])]))

;; =============================================================================
;; Two-Wing Commit Lateral Concave Partition (`+/- 4.5t -> 7.0t` splash-adaptive)
;; =============================================================================

(define COMMIT-CONCAVE-ELIGIBLE-SYMS
  '(marine marauder siege-tank thor thor-ap
    stalker adept immortal colossus archon tempest void-ray
    roach ravager hydralisk corruptor))

(define (partition-commit-concave-wings
         units scx scy ex ey fux fuy
         #:unit-range-fn [unit-range-fn (lambda (_u) 5.0)]
         #:lateral-span [lat-span #f]
         #:splash-near? [splash-near? #f])
  (define pux (fl- 0.0 fuy))
  (define puy fux)
  (define base-lat-span (if lat-span (fl->safe lat-span 4.5) 4.5)) ; physics: 4.5t base lateral wing offset along concave arc
  (define splash-scale
    (cond
      [(number? splash-near?) (clamp-fl (fl->safe splash-near? 0.0) 0.0 1.0)]
      [splash-near? 1.0]
      [else 0.0]))
  ;; Widen lateral wing span continuously from 4.5t (normal) -> 7.0t (splash present),
  ;; preserving any wider caller-supplied #:lateral-span while guaranteeing >= 7.0t under splash.
  (define eff-lat-span
    (flmax base-lat-span (fl+ 4.5 (fl* 2.5 splash-scale)))) ; physics: 4.5t -> 7.0t anti-splash wing widening
  (define-values (elig-cnt rng-sum in-range-cnt elig-dists)
    (for/fold ([ec 0] [rs 0.0] [irc 0] [ds '()]) ([u (in-list units)])
      (define sym (rec-canon-sym u))
      (cond
        [(not (memq sym COMMIT-CONCAVE-ELIGIBLE-SYMS))
         (values ec rs irc ds)]
        [else
         (define ux (rec-x u scx))
         (define uy (rec-y u scy))
         (define rng (flmax 1.5 (fl->safe (unit-range-fn u) 5.0))) ; physics: >=1.5t weapon range floor
         (define d (dist2d-fl ux uy ex ey))
         (values (+ ec 1)
                 (fl+ rs rng)
                 (if (fl<= d rng) (+ irc 1) irc) ; physics: <= weapon range firing envelope
                 (cons d ds))])))
  (cond
    [(< elig-cnt 5) #f] ; pro-data: >=5 deathball/ranged units triggers 2-wing concave when wings hold >=4 units
    [else
     (define mean-rng (fl/ rng-sum (exact->inexact elig-cnt)))
     (define sorted-d (sort elig-dists fl<))
     (define mid (quotient elig-cnt 2))
     (define median-d
       (if (odd? elig-cnt)
           (list-ref sorted-d mid)
           (fl* 0.5 (fl+ (list-ref sorted-d (- mid 1)) (list-ref sorted-d mid)))))
     (define in-range-frac (fl/ (exact->inexact in-range-cnt) (exact->inexact elig-cnt)))
     ;; Back-row fraction gate: keep fanning into 2 concave wings while < 72% of eligible
     ;; units are in firing range and squad median distance is within mean-rng + 6.5t,
     ;; so front-row units entering range never abort back-row arc wrapping!
     (define in-approach-band?
       (and (fl< in-range-frac 0.72) ; pro-data: <72% in-range fraction keeps back-row 30..60% fanning into wrapping arc
            (fl<= median-d (fl+ mean-rng 6.5)))) ; physics: rng + 6.5t outer approach band for median squad distance
     (if (not in-approach-band?)
         #f
         (let* ([sorted-u
                 (sort units
                       (lambda (a b)
                         (define la (fl+ (fl* (fl- (rec-x a scx) scx) pux)
                                         (fl* (fl- (rec-y a scy) scy) puy)))
                         (define lb (fl+ (fl* (fl- (rec-x b scx) scx) pux)
                                         (fl* (fl- (rec-y b scy) scy) puy)))
                         (if (fl= la lb) (< (rec-id a) (rec-id b)) (fl< la lb))))]
                [n-tot (length sorted-u)]
                [k-half (quotient n-tot 2)]
                [left-u (take sorted-u k-half)]
                [right-u (drop sorted-u k-half)])
           (and (>= (length left-u) 4) ; pro-data: >=4-unit wing cohort floor
                (>= (length right-u) 4)
                (list left-u
                      (fl- ex (fl* eff-lat-span pux))
                      (fl- ey (fl* eff-lat-span puy))
                      right-u
                      (fl+ ex (fl* eff-lat-span pux))
                      (fl+ ey (fl* eff-lat-span puy))))))]))
