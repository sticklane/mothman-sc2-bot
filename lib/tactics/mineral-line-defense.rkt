#lang racket/base

;; =============================================================================
;; Layer 4 Tactical Mineral-Line Hazard, Effect-Circle Dodge, Mine Quarantine
;; & FP-4b-Safe Worker-Rush Defense (`lib/tactics/mineral-line-defense.rkt`)
;;
;; Extracted from `lib/bot-runtime.rkt` to enforce single-responsibility Layer 4
;; worker/mineral-line tactical defense consuming Layer 1 `frame-perception`:
;;   1. Multi-base air/ground/siege/drop-ship raid evacuation (`v2-raid-evac-*`)
;;      with pre-pull on enemy Medivac/Warp-Prism mineral-line drop approach and
;;      immediate 1-Widow-Mine trigger (#5193731).
;;   2. Persistent per-base burrowed Widow Mine / stealth-mine quarantine
;;      (`v2-mine-quarantine-ht`): holds raided mineral lines closed until allied
;;      detection (Observer/Overseer/Raven/Static/ScannerSweep effect 6) verifies
;;      the mineral pocket is clear of mines (#5193731).
;;   3. Hostile `obs 'effects` AoE circle lateral patch-dodging (`Liberator`
;;      Defender Zone 8/9, `PsiStorm` 1, `CorrosiveBile` 11, `LurkerSpines` 12),
;;      active even on 1 base (`sc2-def-rd21`), displacing threatened workers to
;;      unzoned mineral patches / safe TownHall flank while blocking saturation
;;      on zoned patches.
;;   4. Pre-breach outer/Natural wall evacuation when defending wall structures
;;      drop below 45% HP+shields under >1.05x enemy bust fire (#5197582, #5198877).
;;   5. Cohesive 3-race (`Zerg`, `Terran`, `Protoss`) batched worker-rush surround
;;      with `FP-4b` post-gather `STOP (4)` synchronization so >=3
;;      recently-gathering defenders never get trimmed down to 2 attackers
;;      (#5197580, #5198868, #5198874).
;; =============================================================================

(require racket/flonum
         racket/format
         racket/list
         racket/promise
         racket/math
         racket/set
         "../sc2-game-constants.rkt"
         "air-cover.rkt"
         "worker-escape.rkt"
         "worker-recall.rkt"
         (only-in "live-hazards.rkt" projectile-hazards)
         (prefix-in placement: "../sc2-placement.rkt")
         "../perception/frame-perception.rkt"
         "../perception/worker-route.rkt")

(provide (struct-out mld-intent-spec)
         (struct-out mld-camera-spec)
         (struct-out mineral-line-defense-result)
         (struct-out worker-rush-surround-result)
         reset-mineral-line-defense-scratch!
         home-cannon-hazards
         in-cannon-zone?
         extract-hostile-keepout-circles
         mineral-patch-in-hostile-effect-zone?
         make-worker-charge-check
         harass-defender-count builder-contact? worker-defense-count! last-line-overrun?
         rotating-defender? make-worker-volley-check
         worker-defense-targets
         worker-rush-contact worker-rush-melee
         step-cohesive-worker-rush-surround!
         step-mineral-line-defense!)

(struct mld-intent-spec
  (source
   priority
   squad-or-group-id
   unit-tags
   ability-id
   target-kind
   target-x
   target-y
   target-unit-tag)
  #:transparent)

(define (make-mld-intent
         #:source source
         #:priority priority
         #:squad-or-group-id squad-or-group-id
         #:unit-tags unit-tags
         #:ability-id ability-id
         #:target-kind [target-kind 'none]
         #:target-x [target-x 0.0]
         #:target-y [target-y 0.0]
         #:target-unit-tag [target-unit-tag 0])
  (mld-intent-spec
   source
   priority
   squad-or-group-id
   unit-tags
   ability-id
   target-kind
   (exact->inexact target-x)
   (exact->inexact target-y)
   target-unit-tag))

(struct mld-camera-spec
  (region-id
   focus-x
   focus-y
   salience
   urgent-crisis?
   min-dwell-loops)
  #:transparent)

(define (in-viewport-box? free-camera? cx cy x y w h)
  (define fcx (exact->inexact cx))
  (define fcy (exact->inexact cy))
  (define fx (exact->inexact x))
  (define fy (exact->inexact y))
  (define hw (fl* 0.5 (exact->inexact w))) ; physics: half viewport box width
  (define hh (fl* 0.5 (exact->inexact h))) ; physics: half viewport box height
  (or free-camera?
      (and (fl>= fx (fl- fcx hw))
           (fl<= fx (fl+ fcx hw))
           (fl>= fy (fl- fcy hh))
           (fl<= fy (fl+ fcy hh)))))

(struct mineral-line-defense-result
  (active-evac-wset          ;; mutable-seteqv of evacuated / circle-dodging worker tags
   cleared-raid-halls        ;; hall tags that completed the clear interval this frame
   quarantined-th-set        ;; immutable seteqv of TownHall tags under burrowed-mine quarantine
   quarantine-hazard-pts     ;; list of (cons mx my) for detector + ranged army routing
   zoned-keepout-circles     ;; list of #(cx cy patch-keepout-r) for active hostile AoE effects
   intents                   ;; list of mld-intent-spec (newest-first, ready to append)
   cam-bids                  ;; list of mld-camera-spec
   pending-raid-commits      ;; list of #(wid tid dx dy) for v2-raid-evac-worker-ht commit
   stranded-lines            ;; trapped miners and safe working receivers
   pending-effect-commits)   ;; list of #(wid tid dx dy) for v2-effect-circle-dodge-ht commit
  #:transparent)

(struct escape-attempt (order origin previous) #:transparent)
(struct crossing-sample (order x y frame) #:transparent)

(struct worker-rush-surround-result
  (injured-pull-wset         ;; mutable-seteqv of injured pulled-back defender worker tags
   handled-surround?         ;; boolean: #t if cohesive surround handled leased-def-worker-tags directly
   intents                   ;; list of mld-intent-spec
   cam-bids)                 ;; list of mld-camera-spec
  #:transparent)

(define (safe-int v [default 0])
  (cond
    [(exact-integer? v) (max 0 v)]
    [(and (real? v) (not (nan? v)) (not (infinite? v)))
     (max 0 (inexact->exact (floor v)))]
    [else default]))

(define (safe-fl v [default 0.0])
  (if (and (real? v) (not (nan? v)) (not (infinite? v)))
      (exact->inexact v)
      default))

(define (dist2d x1 y1 x2 y2)
  (define dx (- (exact->inexact x2) (exact->inexact x1)))
  (define dy (- (exact->inexact y2) (exact->inexact y1)))
  (sqrt (+ (* dx dx) (* dy dy))))

(define (rec-type-sym r)
  (define raw (or (hash-ref r 'type #f) (hash-ref r 'unit-type #f) 'unknown))
  (if (symbol? raw) raw 'unknown))

(define (canon-unit-sym r)
  (sc2-canonical-unit-sym (rec-type-sym r)))

(define (canon-struct-sym r)
  (sc2-canonical-structure-sym (rec-type-sym r)))

(define (rec-hallucination? r)
  (and (hash? r)
       (or (eq? (hash-ref r 'is-hallucination #f) #t)
           (eq? (hash-ref r 'hallucination? #f) #t)
           (eq? (hash-ref r 'hallucination #f) #t))))

(define (rec-total-hp-sh u [default-hp 40.0])
  (if (hash-has-key? u 'hull-hp)
      (safe-fl (hash-ref u 'hp default-hp) default-hp)
      (+ (safe-fl (hash-ref u 'hp (hash-ref u 'health default-hp)) default-hp)
         (safe-fl (hash-ref u 'shield 0.0) 0.0))))

(define (rec-max-hp-sh u [default-max 40.0])
  (define mhp (safe-fl (hash-ref u 'max-hp (hash-ref u 'health-max (hash-ref u 'max-health 0.0))) 0.0))
  (define msh (safe-fl (hash-ref u 'max-shield (hash-ref u 'shield-max 0.0)) 0.0))
  (define tot (+ mhp msh))
  (if (> tot 0.0) tot default-max))

;; All surviving attackers must still be visible. Require motion away
;; from both the hall and the mining line on two clear observations.
(define (raid-withdrawing? fp pending clear-age thx thy mcx mcy)
  (and (positive? clear-age)
       (for/and ([tag (in-set pending)])
         (define motion (hash-ref (frame-perception-enemy-motion fp) tag #f))
         (define enemy (hash-ref (frame-perception-enemy-by-tag fp) tag #f))
         (and motion enemy (<= (fp-motion-loops motion) clear-age)
              (let ([x (hash-ref enemy 'x)] [y (hash-ref enemy 'y)])
                (define (leaving? ax ay)
                  (define previous
                    (dist2d (- x (fp-motion-dx motion)) (- y (fp-motion-dy motion)) ax ay))
                  (and (> previous 16.0) ; physics: beyond the outer raid perimeter
                       (> (dist2d x y ax ay) previous)))
                (and (leaving? thx thy) (leaving? mcx mcy)))))))

(define (melee-raider? sym) (memq sym '(zergling zealot)))
(define melee-contact-radius 1.5) ; physics: touching radii plus melee reach and movement between observations

(define worker-retry-sec 1.07) ; governor-param: time between individual move attempts

(define (recent-damage? w frame hits)
  (define last-hit (hash-ref hits (hash-ref w 'id 0) #f))
  (and last-hit (<= 0 (- frame last-hit) (SC2-SECONDS->FRAMES 2.14)))) ; physics: 48 loops of damage history

;; A wave can run past the home guard. Let healthy miners join the
;; defense before the first hit only on a collision course under cover.
(define (last-line-overrun? fp enemies supply hits defenders)
  (define halls (frame-perception-ally-completed-ths fp))
  (define reach (+ melee-contact-radius
                   (* worker-retry-sec (hash-ref (sc2-unit-combat-stats 'zergling) 'speed))))
  ;; A pack turning to fight the wall can be just as close. Require
  ;; measured movement through a miner's collision circle before the
  ;; next dodge. Missing motion leaves the usual contact rule intact.
  (define (closing? e a)
    (define motion (hash-ref (frame-perception-enemy-motion fp) (hash-ref e 'id 0) #f))
    (define horizon (SC2-SECONDS->FRAMES worker-retry-sec))
    (define facing (hash-ref e 'facing #f))
    (and motion (real? facing) (<= 1 (fp-motion-loops motion) horizon)
         (let* ([x (- (fp-entry-x a) (hash-ref e 'x))]
                [y (- (fp-entry-y a) (hash-ref e 'y))]
                [dx (fp-motion-dx motion)] [dy (fp-motion-dy motion)]
                [dot (+ (* x dx) (* y dy))]
                [speed2 (+ (* dx dx) (* dy dy))]
                [width (+ (unit-collision-radius 'zergling) (unit-collision-radius (fp-entry-sym a)))])
           (and (positive? dot)
                (positive? (+ (* x (cos facing)) (* y (sin facing))))
                (<= (abs (- (* x (sin facing)) (* y (cos facing)))) width)
                (<= (* dot (fp-motion-loops motion)) (* speed2 horizon))
                (<= (sqr (- (* x dy) (* y dx))) (* speed2 (sqr width)))))))
  ;; The rear ranks turn as they queue behind a fight. Only the
  ;; front of the pack can show that it is running through the gap.
  (define (leading? e a)
    (define lead
      (fp-grid-nearest (frame-perception-enemy-ground-grid fp)
                       (fp-entry-x a) (fp-entry-y a) reach
                       #:include-bldgs? #f
                       #:pred (lambda (b)
                                (and (eq? (fp-entry-sym b) 'zergling)
                                     (eqv? (hash-ref (fp-entry-unit b) 'display-type 1) 1)
                                     (not (fp-entry-hallucination? b))))))
    (and lead (eqv? (fp-entry-tag lead) (hash-ref e 'id 0))))
  ;; A pack circling a defender or a building can briefly face the
  ;; mineral line. Wait for contact if the fight is already there.
  (define (busy? e)
    (fp-grid-ormap-within
     (frame-perception-ally-all-grid fp) (hash-ref e 'x) (hash-ref e 'y) reach
     (lambda (b _)
       (define u (fp-entry-unit b))
       (and (not (fp-entry-true-worker? b)) (not (fp-entry-air? b))
            (or (fp-entry-bldg? b) (fp-entry-combat? b))
            (or (recent-damage? u (frame-perception-frame fp) hits)
                (and (fp-entry-bldg? b) (< 0.0 (rec-total-hp-sh u) (rec-max-hp-sh u))))))))
  (and (pair? halls) (null? (cdr halls))
       (pair? enemies)
       ;; Do not send the group back to mining at supply parity
       ;; while the same melee fight is still in contact.
       (or (pair? defenders)
           (> (* (length enemies) (sc2-unit-on-field-supply 'zergling)) supply))
       (for/and ([e (in-list enemies)])
         (and (eq? (canon-unit-sym e) 'zergling)
              (eqv? (hash-ref e 'display-type 1) 1)
              (not (rec-hallucination? e))))
       (for/or ([e (in-list enemies)])
         (fp-grid-ormap-within
          (frame-perception-ally-ground-grid fp) (hash-ref e 'x) (hash-ref e 'y)
          reach
          (lambda (a d2)
            (and (fp-entry-true-worker? a)
                 (or (and (<= d2 (sqr melee-contact-radius))
                          (or (memv (fp-entry-tag a) defenders)
                              (recent-damage? (fp-entry-unit a) (frame-perception-frame fp) hits)))
                     (and (closing? e a) (leading? e a)
                          (not (busy? e)) (mobile-cover? fp e #f)))
                 (<= (dist2d (fp-entry-x a) (fp-entry-y a)
                             (hash-ref (car halls) 'x) (hash-ref (car halls) 'y))
                     SC2-BASE-RESOURCE-RADIUS)))
          #:include-bldgs? #f))))

(define (worker-volley-damage e sym w)
  (compute-exact-hit-damage-vs-target
   sym (canon-unit-sym w)
   #:attacker-upgrades (hash-ref e 'attack-upgrade-level 0)
   #:target-armor-upg (hash-ref w 'armor-upgrade-level 0)
   #:target-shield-upg (hash-ref w 'shield-upgrade-level 0)
   #:target-shields (hash-ref w 'shield 0)))

(define (make-worker-volley-check w)
  ;; One shot per attacker on a single cargo trip. A bend in the route
  ;; can bring the same shooter into range on several segments.
  (define seen (make-hasheqv))
  (define remaining (rec-total-hp-sh w))
  (lambda (entry)
    (define tag (fp-entry-tag entry))
    (unless (hash-has-key? seen tag)
      (hash-set! seen tag #t)
      (set! remaining (- remaining (worker-volley-damage (fp-entry-unit entry) (fp-entry-sym entry) w))))
    (<= remaining 0.0)))

(define (wounded? w)
  (< (rec-total-hp-sh w) (* 0.78 (rec-max-hp-sh w)))) ; pro-data: existing mineral-line rotation threshold

(define (following-evacuation? w frame prior)
  (define x (hash-ref w 'order-target-x #f))
  (define y (hash-ref w 'order-target-y #f))
  (and prior
       (<= 0 (vector-ref prior 1) frame)
       (eqv? (hash-ref w 'order-ability-id #f) 16)
       (real? x) (real? y)
       (evac-target? x y prior)))

(define (evac-target? x y prior)
  (<= (dist2d x y (vector-ref prior 2) (vector-ref prior 3)) 2.5)) ; physics: minimap MOVE snapping

;; Require an attacker in melee contact. Count the rest of the surround
;; only if their attack order is active and they can reach this fight
;; within one worker move interval. A defense assignment alone can be
;; on the other side of the ramp.
(define (worker-screen? grid front leases workers rotating attackers retry-sec)
  (define (distance w)
    (define x (hash-ref w 'x))
    (define y (hash-ref w 'y))
    (define stats (sc2-unit-combat-stats (canon-unit-sym w)))
    (define reach (+ melee-contact-radius (* retry-sec (hash-ref stats 'speed))))
    (define near
      (fp-grid-nearest grid x y reach #:include-bldgs? #f
                       #:pred (lambda (e) (hash-ref front (fp-entry-tag e) #f))))
    (and near (dist2d x y (fp-entry-x near) (fp-entry-y near))))
  (define guards
    (for/list ([id (in-set leases)]
               #:do [(define w (hash-ref workers id #f))]
               #:when (and w (not (wounded? w))
                           (memv (hash-ref w 'order-ability-id 0) '(23 24 25 3674))) ; sc2-constant: attack
               #:do [(define d (distance w))]
               #:when d)
      d))
  (and (>= (length guards) 6) ; pro-data: standard worker surround
       (> (length guards) rotating)
       (>= (+ (length guards) rotating) attackers)
       (ormap (lambda (d) (<= d melee-contact-radius)) guards)))

;; Don't replace escaping miners with a fresh wave from another base.
;; Only a whole-line evacuation with a confirmed MOVE in progress closes
;; a site. A second base sharing the contact can still defend itself.
(define (worker-defense-targets fp enemies halls frame states orders)
  (cond
    [(or (null? enemies) (hash-empty? states) (hash-empty? orders)
         (null? halls) (null? (cdr halls))) enemies]
    [else
     (define leaving
       (for/seteqv ([(wid prior) (in-hash orders)]
                    #:when (hash-has-key? states (vector-ref prior 0))
                    #:do [(define worker (fp-ally-unit-by-tag fp wid))]
                    #:when (and worker (following-evacuation? worker frame prior)))
         (vector-ref prior 0)))
     (define ready (for/seteqv ([hall (in-list halls)]) (hash-ref hall 'id)))
     (define (defend? enemy)
       (define (near-hall? evacuating?)
         (fp-grid-ormap-within
          (frame-perception-ally-all-grid fp)
          (hash-ref enemy 'x) (hash-ref enemy 'y) 16.0 ; physics: worker defense combat breach perimeter
          (lambda (entry _d2)
            (define tid (fp-entry-tag entry))
            (and (set-member? ready tid)
                 (eq? evacuating? (set-member? leaving tid))))))
       (or (not (melee-raider? (canon-unit-sym enemy)))
           (not (near-hall? #t))
           (near-hall? #f)))
     (if (set-empty? leaving) enemies (filter defend? enemies))]))

;; A combat lease removes the worker from the evacuation group. Preserve a
;; confirmed escape while its MOVE is still active, even for a healthy miner.
(define (rotating-defender? fp w frame hits scratch)
  (define orders (hash-ref scratch 'v2-raid-evac-worker-ht #hasheqv()))
  (define prior (hash-ref orders (hash-ref w 'id) #f))
  (or (following-evacuation? w frame prior)
      (and (worker-nova-threat fp w) #t)
      (and (recent-damage? w frame hits)
           (wounded? w)
           (or (and prior #t)
               (fp-grid-ormap-within
                (frame-perception-enemy-ground-grid fp)
                (hash-ref w 'x) (hash-ref w 'y) melee-contact-radius
                (lambda (ee _d2)
                  (define e (fp-entry-unit ee))
                  (and (melee-raider? (canon-unit-sym e)) (not (rec-hallucination? e))))
                #:include-bldgs? #f)))))

;; Only one mining base is eligible for an individual air rotation.
(struct air-rotation (site base raider tags) #:transparent)

(define (reset-mineral-line-defense-scratch! l2s)
  (when (hash? l2s)
    (hash-remove! l2s 'air-rotation)
    (hash-remove! l2s 'mine-approaches)
    (hash-remove! l2s 'v2-raid-evac-state-ht)
    (hash-remove! l2s 'v2-raid-evac-worker-ht)
    (hash-remove! l2s 'v2-raid-evac-last-frame)
    (hash-remove! l2s 'v2-raid-prev-worker-pos-ht)
    (hash-remove! l2s 'raid-move-origins)
    (hash-remove! l2s 'raid-crossings)
    (hash-remove! l2s 'shelter-departures)
    (hash-remove! l2s 'v2-recent-worker-death-sites)
    (hash-remove! l2s 'v2-mine-quarantine-ht)
    (hash-remove! l2s 'v2-recent-dropship-near-th-ht)
    (hash-remove! l2s 'v2-effect-circle-dodge-ht)
    (hash-remove! l2s 'v2-wr-surround-stop-frame)
    (hash-remove! l2s 'v2-worker-last-wire-gather-ht)))

;; Parse damage zones and friendly Scanner Sweep detection circles.
;; Each hostile circle is `#(cx cy base-radius worker-keepout-r patch-keepout-r)`.
;; A Nova also carries its observed travel direction and projectile tag.
;; Each friendly scan circle is `#(cx cy detect-r)`.
(define (extract-mineral-effect-circles raw-effects fp)
  ;; Novas and Reaper grenades arrive as units, separate from raw effects.
  (define projectiles
    (if fp
        (for/list ([hz (in-list (projectile-hazards fp))])
          (define r (third hz))
          (vector (first hz) (second hz) r (+ r 1.25) (+ r 1.75) (fifth hz) (sixth hz))) ; physics: squad warning and patch margin
        '()))
  (if (not (list? raw-effects))
      (values projectiles '())
      (for/fold ([haz projectiles] [scans '()]) ([ef (in-list raw-effects)] #:when (hash? ef))
        (define eid (safe-int (hash-ref ef 'effect-id (hash-ref ef 'effect_id (hash-ref ef 'id 0))) 0))
        (define etp (let ([t (hash-ref ef 'type 'none)]) (if (symbol? t) t 'none)))
        (define alliance (safe-int (hash-ref ef 'alliance 0) 0))
        (define friendly?
          (or (eq? (hash-ref ef 'friendly? #f) #t)
              (= alliance 1))) ; sc2-constant: Alliance.Self = 1
        (define ex (safe-fl (hash-ref ef 'x 0.0) 0.0))
        (define ey (safe-fl (hash-ref ef 'y 0.0) 0.0))
        (define raw-r (safe-fl (hash-ref ef 'radius 0.0) 0.0))
        (cond
          [(and (= ex 0.0) (= ey 0.0))
           (values haz scans)]
          [(and friendly? (or (= eid 6) (eq? etp 'scanner-sweep))) ; sc2-constant: EffectId 6 = ScannerSweep
           (define sr (if (> raw-r 1.0) raw-r 12.5)) ; physics: 13.0t Scanner Sweep detection radius
           (values haz (cons (vector ex ey sr) scans))]
          ;; Both sides take damage from Storm and Bile.
          [(or (= eid 1) (memq etp '(psi-storm psionic-storm)))
           (define r (if (> raw-r 0.5) raw-r (sc2-spell-effect-radius 'psi-storm)))
           (values (cons (vector ex ey r (+ r 0.85) (+ r 1.35)) haz) scans)] ; physics: body and patch clearance
          [(or (= eid 11) (eq? etp 'corrosive-bile))
           (define r (if (> raw-r 0.3) raw-r 1.0)) ; sc2-constant: Corrosive Bile impact zone
           (values (cons (vector ex ey r (+ r 0.95) (+ r 1.45)) haz) scans)] ; physics: +0.95t Bile dodge < +1.45t patch keep-out hysteresis
          [(not friendly?)
           (cond
             [(or (= eid 8) (= eid 9)
                  (memq etp '(liberator-defender-zone-setup liberator-defender-zone)))
              (define r (if (> raw-r 1.0) raw-r 5.0)) ; sc2-constant: 5.0t Liberator Defender Zone radius
              (values (cons (vector ex ey r (+ r 0.65) (+ r 1.15)) haz) scans)] ; physics: +0.65t worker dodge < +1.15t patch keep-out hysteresis
             [(or (= eid 12) (eq? etp 'lurker-spines))
              (define r (if (> raw-r 0.5) raw-r 1.5)) ; sc2-constant: Lurker Spines line burst
              (values (cons (vector ex ey r (+ r 0.85) (+ r 1.35)) haz) scans)] ; physics: +0.85t Spines dodge < +1.35t patch keep-out hysteresis
             [else (values haz scans)])]
          [else (values haz scans)]))))

(define (home-cannon-hazards fp)
  ;; The detector index only admits completed structures. In-progress
  ;; Cannons remain valid worker targets until they can fire.
  (cond
    [(or (not (frame-perception? fp)) (zero? (fp-enemy-count fp 'photon-cannon))) '()]
    [else
     (define reach cannon-worker-range)
     (for/list ([b (in-list (frame-perception-enemy-detectors fp))]
                #:when (and (eq? (canon-struct-sym b) 'photon-cannon)
                            (armed-cannon? b)
                            (real? (hash-ref b 'x #f)) (real? (hash-ref b 'y #f)))
                #:when (fp-grid-ormap-within
                        (frame-perception-ally-all-grid fp)
                        (hash-ref b 'x) (hash-ref b 'y) 38.0 ; physics: home perimeter
                        (lambda (e _d2)
                          (and (fp-entry-bldg? e)
                               (memq (fp-entry-sym e) SC2-TOWNHALL-STRUCTURE-SYMS)))))
       (vector (hash-ref b 'x) (hash-ref b 'y) reach
               (+ reach (unit-collision-radius 'scv))
               (+ reach 1.0)))])) ; physics: a worker can mine a patch from its near edge

(define (in-cannon-zone? x y hazards)
  (for/or ([c (in-list hazards)])
    (<= (dist2d x y (vector-ref c 0) (vector-ref c 1)) (vector-ref c 3))))

(define (extract-hostile-keepout-circles raw-effects [cannon-hazards '()]
                                         #:clearance [clearance #f] #:perception [fp #f])
  (define-values (haz _scans) (extract-mineral-effect-circles raw-effects fp))
  (define circles (append haz cannon-hazards))
  (if clearance
      (for/list ([h (in-list circles)])
        (vector (vector-ref h 0) (vector-ref h 1) (+ (vector-ref h 2) clearance)))
      (patch-keepouts circles)))

(define (patch-keepouts hazards)
  (for/list ([hv (in-list hazards)])
    (vector (vector-ref hv 0) (vector-ref hv 1) (vector-ref hv 4))))

(define (mineral-patch-in-hostile-effect-zone? mx my zoned-keepout-circles)
  (and (pair? zoned-keepout-circles)
       (for/or ([cv (in-list zoned-keepout-circles)])
         (<= (dist2d mx my (vector-ref cv 0) (vector-ref cv 1))
             (vector-ref cv 2)))))

;; -----------------------------------------------------------------------------
;; Cohesive 3-Race Worker-Rush Batched Surround & FP-4b Post-Gather Guard
;; -----------------------------------------------------------------------------
(define (faster-ranged-raider? e)
  (define sym (canon-unit-sym e))
  (define stats (sc2-unit-combat-stats sym))
  (and (not (rec-hallucination? e))
       (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE sym)
       (not (sc2-unit-is-flying-sym? sym))
       (sc2-unit-can-attack-ground? sym)
       (> (hash-ref stats 'ground-range) 1.0) ; physics: ranged fire
       (> (raider-speed e sym stats) (hash-ref (sc2-unit-combat-stats 'scv) 'speed)))) ; physics: same speed for all miners

;; A mobile defender must be able to hit the raider where it is now. A
;; Queen on the opposite side of the Hatchery may be too far away.
(define (covered-skirmisher? fp e [retreating #f])
  (define sym (canon-unit-sym e))
  (define stats (sc2-unit-combat-stats sym))
  (and (faster-ranged-raider? e)
       (not (hash-ref stats 'can-cloak?))
       (positive? (hash-ref stats 'ground-dps))
       (zero? (hash-ref stats 'splash-radius))
       (mobile-cover? fp e retreating)))

(define (mobile-cover? fp e retreating)
  (define sym (canon-unit-sym e))
  (define stats (sc2-unit-combat-stats sym))
  (fp-grid-ormap-within
   (frame-perception-ally-ground-grid fp) (hash-ref e 'x) (hash-ref e 'y)
   14.0 ; physics: local ground cover radius
   (lambda (d d2)
     (define ds (fp-entry-sym d))
     (define u (fp-entry-unit d))
     (define weapon (sc2-unit-combat-stats ds))
     (and (not (fp-entry-true-worker? d))
          (not (fp-entry-hallucination? d))
          (not (and (set? retreating) (set-member? retreating (fp-entry-tag d))))
          (>= (hash-ref u 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS)
          (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE ds)
          (positive? (hash-ref weapon 'speed)) ; stationary modes can have minimum range
          (>= (hash-ref weapon 'ground-dps) (hash-ref stats 'ground-dps))
          (>= (hash-ref weapon 'ground-range) (hash-ref stats 'ground-range))
          (<= d2 (sqr (+ (unit-collision-radius ds) (unit-collision-radius sym)
                         (hash-ref weapon 'ground-range))))))
   #:include-bldgs? #f))

;; Search beyond the attackers eligible for a defense order. Reinforcements
;; can reach a miner during the walk or its first attack cycle.
;; Count a possible first volley or sustained exposure, whichever is larger.
(define (exposed-worker-charge? grid w target pursuit-limit)
  (define x (hash-ref w 'x))
  (define y (hash-ref w 'y))
  (define dx (- (fp-entry-x target) x))
  (define dy (- (fp-entry-y target) y))
  (define d (sqrt (+ (sqr dx) (sqr dy))))
  (define sym (canon-unit-sym w))
  (define worker (sc2-unit-combat-stats sym))
  (define wr (unit-collision-radius sym))
  (define speed (hash-ref worker 'speed))
  (define walk (- d wr (unit-collision-radius (fp-entry-sym target))
                  (hash-ref worker 'ground-range)))
  (define time (+ (/ walk speed) (hash-ref worker 'weapon-period)))
  (define remaining (rec-total-hp-sh w))
  (cond
    [(<= d melee-contact-radius) #f]
    [(> d pursuit-limit) #t]
    [else
     (fp-grid-ormap-within
      grid (+ x (* dx (/ walk d))) (+ y (* dy (/ walk d)))
      16.0 ; physics: local combat perimeter around the point of contact
      (lambda (entry d2)
        (define es (fp-entry-sym entry))
        (define stats (hash-ref SC2-UNIT-COMBAT-STATS-TABLE es #f))
        (and stats (not (fp-entry-hallucination? entry))
             (positive? (hash-ref stats 'ground-dps))
             (> (hash-ref stats 'ground-range) 1.0) ; physics: ranged support
             (let* ([reach (+ (hash-ref stats 'ground-range) wr (unit-collision-radius es))]
                    [move (raider-speed (fp-entry-unit entry) es stats)]
                    [ex (- (fp-entry-x entry) x)]
                    [ey (- (fp-entry-y entry) y)]
                    [along (/ (+ (* ex dx) (* ey dy)) d)]
                    [across (/ (- (* ex dy) (* ey dx)) d)]
                    [half (sqrt (max 0.0 (- (sqr reach) (sqr across))))]
                    [exposed (max 0.0 (- (min walk (+ along half))
                                         (max 0.0 (- along half))))]
                    [shot (if (<= d2 (sqr (+ reach (* move time))))
                              (hash-ref stats 'weapon-period) 0.0)])
               (set! remaining (- remaining (* (hash-ref stats 'ground-dps)
                                                (max shot (/ exposed speed)))))
               (<= remaining 0.0))))
      #:include-bldgs? #f)]))
(struct mine-approach (worker start last) #:transparent)

;; Enemy cooldown can read zero after a shot. Keep the group back until
;; a single attacking worker stays inside each mine's trigger range for
;; a full targeting delay. A replacement must survive its own approach.
(define (worker-defense-count! fp scratch enemies available retained attackers)
  (define normal (min available (max retained (+ attackers 2)))) ; governor-param: match rushers plus two
  (cond
    [(or (null? enemies)
         (not (andmap (lambda (e) (eq? (canon-unit-sym e) 'widow-mine)) enemies)))
     (hash-remove! scratch 'mine-approaches)
     normal]
    [else
     (define frame (frame-perception-frame fp))
     (define stats (sc2-unit-combat-stats 'widow-mine-burrowed))
     (define delay (SC2-SECONDS->FRAMES (hash-ref stats 'damage-point)))
     (define targets (for/seteqv ([e (in-list enemies)]) (hash-ref e 'id)))
     (define prev (hash-ref scratch 'mine-approaches #hasheqv()))
     (define now (make-hasheqv))
     (define (attacking? w)
       (and (memv (hash-ref w 'order-ability-id 0) '(23 24 25 3674)) ; sc2-constant: attack
            (set-member? targets (hash-ref w 'order-target-id #f))))
     (define reach (hash-ref stats 'ground-range))
     (for ([mine (in-list enemies)]
           #:when (or (eq? (rec-type-sym mine) 'widow-mine-burrowed)
                      (hash-ref mine 'is-burrowed #f)))
       (define id (hash-ref mine 'id))
       (define x (hash-ref mine 'x))
       (define y (hash-ref mine 'y))
       (define prior (hash-ref prev id #f))
       (define lead (and prior (fp-ally-unit-by-tag fp (mine-approach-worker prior))))
       (cond
         ;; Reinforcements can move closer. Keep the original worker's
         ;; observation window while it remains in the threatened area.
         [(and lead (<= 0 (- frame (mine-approach-last prior)) delay)
               (attacking? lead)
               (<= (dist2d x y (hash-ref lead 'x) (hash-ref lead 'y)) reach))
          (hash-set! now id (struct-copy mine-approach prior [last frame]))]
         [else
          (define guard
            (fp-grid-nearest (frame-perception-ally-ground-grid fp) x y reach
                             #:include-bldgs? #f
                             #:pred (lambda (e)
                                      (and (fp-entry-true-worker? e) (attacking? (fp-entry-unit e))))))
          (when guard
            (hash-set! now id (mine-approach (fp-entry-tag guard) frame frame)))]))
     (hash-set! scratch 'mine-approaches now)
     (if (and (= (hash-count now) (length enemies))
              (for/and ([a (in-hash-values now)]) (>= (- frame (mine-approach-start a)) delay)))
         normal
         (min available 1))])) ; physics: one isolated splash target

;; Both new and retained attack leases remove a miner from damage rotation.
;; Only a worker already in contact can skip its own approach check.
(define (make-worker-charge-check fp enemies bases worker-emergency?)
  (define last-base? (and (pair? bases) (null? (cdr bases))))
  (define (mobile-attacker? e)
    (define sym (canon-unit-sym e))
    (define stats (hash-ref SC2-UNIT-COMBAT-STATS-TABLE sym #f))
    (and stats (not (rec-hallucination? e))
         (not (sc2-unit-is-flying-sym? sym))
         (positive? (hash-ref stats 'speed))
         (positive? (hash-ref stats 'ground-dps))
         (or last-base? (> (hash-ref stats 'ground-range) 1.0)))) ; physics: ranged fire
  (cond
    ;; A caster mixed into a wave does not remove its covering fire.
    ;; At the last base, test the approach whenever a mobile attacker
    ;; is present. Elsewhere this check only limits ranged pursuit.
    [(or worker-emergency? (null? bases) (null? enemies)
         (not (if last-base?
                  (ormap mobile-attacker? enemies)
                  (andmap mobile-attacker? enemies))))
     (lambda (_w) #f)]
    [else
     (define faster? (if (or last-base? (pair? (cdr enemies)))
                         (andmap faster-ranged-raider? enemies)
                         (covered-skirmisher? fp (car enemies))))
     ;; Adjacent miners may help a worker already fighting one skirmisher.
     ;; The rest of the line must not chase it. Still check supporting fire.
     (define pursuit-limit
       (cond
         [(not faster?) +inf.0]
         [(and (null? (cdr enemies))
               (fp-grid-ormap-within
                (frame-perception-ally-ground-grid fp)
                (hash-ref (car enemies) 'x) (hash-ref (car enemies) 'y)
                melee-contact-radius (lambda (e _d2) (fp-entry-true-worker? e))
                #:include-bldgs? #f))
          (* 2 melee-contact-radius)] ; physics: one additional ring of workers
         [else melee-contact-radius]))
     (define grid (frame-perception-enemy-ground-grid fp))
     (define targets (for/seteqv ([e (in-list enemies)]) (hash-ref e 'id)))
     ;; The defense squad fights around its own hall. A ranged raid at
     ;; another base cannot give these miners a target. Check both fresh
     ;; and retained leases, even while the first base is evacuating.
     (define hall-tags
       (and (not last-base?)
            (for/seteqv ([b (in-list bases)] #:when (hash? b)) (hash-ref b 'id #f))))
     (lambda (w)
       (define x (hash-ref w 'x))
       (define y (hash-ref w 'y))
       (define hall
         (and hall-tags
              (fp-grid-nearest (frame-perception-ally-all-grid fp) x y
                               22.0 ; physics: worker defense leash
                               #:include-bldgs? #t
                               #:pred (lambda (e) (set-member? hall-tags (fp-entry-tag e))))))
       (define (candidate? e)
         (and (set-member? targets (fp-entry-tag e))
              (or (not hall)
                  (<= (dist2d x y (fp-entry-x e) (fp-entry-y e)) melee-contact-radius)
                  (<= (dist2d (fp-entry-x hall) (fp-entry-y hall) (fp-entry-x e) (fp-entry-y e))
                      16.0)))) ; physics: combat breach perimeter around this hall
       (define target
         (fp-grid-nearest grid x y
                          38.0 ; physics: worker leash plus defense perimeter
                          #:include-bldgs? #f #:pred candidate?))
       (or (not target) (exposed-worker-charge? grid w target pursuit-limit)))]))

;; A lone scout at the wall can keep hitting an SCV while it builds.
;; Require a fresh hit and a real foundation. A build order alone can
;; belong to an SCV that has not reached the site yet.
(define (builder-contact? fp enemies claimed hits frame)
  (and (pair? enemies) (null? (cdr enemies))
       (eq? (frame-perception-race fp) 'Terran)
       (let ([e (car enemies)])
         (and (memq (canon-unit-sym e) '(probe scv drone))
              (eqv? (hash-ref e 'display-type 1) 1)
              (not (rec-hallucination? e))
              (fp-grid-ormap-within
               (frame-perception-ally-ground-grid fp)
               (hash-ref e 'x) (hash-ref e 'y) melee-contact-radius
               (lambda (w _)
                 (define id (fp-entry-tag w))
                 (define hit (hash-ref hits id #f))
                 ;; The claim set also covers scouts. Check the actual order.
                 (define worker (fp-entry-unit w))
                 (define building (hash-ref worker 'build-target #f))
                 (define target (hash-ref worker 'order-target-id 0))
                 (and (eq? (fp-entry-sym w) 'scv)
                      (set-member? claimed id)
                      hit (<= 0 (- frame hit) (SC2-SECONDS->FRAMES 1.07)) ; physics: one worker attack period
                      (fp-grid-ormap-within
                       (frame-perception-ally-all-grid fp) (fp-entry-x w) (fp-entry-y w)
                       3.0 ; physics: construction reach around a town hall
                       (lambda (b _)
                         (define site (fp-entry-unit b))
                         (and (fp-entry-bldg? b)
                              (if building
                                  (eq? building (fp-entry-sym b))
                                  (and (positive? (safe-int target 0))
                                       (eqv? target (fp-entry-tag b))))
                              (not (hash-ref site 'in-transit? #f))
                              (< 0.0 (hash-ref site 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS))))))
               #:include-bldgs? #f)))))

;; Spare a second miner to defend an occupied builder or match a pair
;; fighting the same miner if the economy can spare a second defender.
(define (harass-defender-count fp enemies available spare #:builder-contact? [guard? #f])
  (cond
    [(<= available 4) 0] ; governor-param: preserve four miners
    [guard? (min 2 spare (- available 4))] ; governor-param: leave four miners
    [(and (>= spare 2) (= (length enemies) 2)
          (for/and ([e (in-list enemies)])
            (and (memq (canon-unit-sym e) '(probe scv drone))
                 (eqv? (hash-ref e 'display-type 1) 1)
                 (not (rec-hallucination? e))))
          (fp-grid-ormap-within
           (frame-perception-ally-ground-grid fp)
           (hash-ref (car enemies) 'x) (hash-ref (car enemies) 'y) melee-contact-radius
           (lambda (w _)
             (and (fp-entry-true-worker? w)
                  (<= (dist2d (fp-entry-x w) (fp-entry-y w)
                              (hash-ref (cadr enemies) 'x) (hash-ref (cadr enemies) 'y))
                      melee-contact-radius)))
           #:include-bldgs? #f))
     2]
    [else 1]))

(define (at-worker-median workers try-at)
  (define mid (quotient (length workers) 2))
  (define (middle axis)
    (list-ref (sort (map (lambda (w) (hash-ref w axis)) workers) <) mid))
  (try-at (middle 'x) (middle 'y)))

(define (worker-rush-melee fp visible defenders cx cy)
  ;; A second group can pull the center of the rush away from the fight.
  ;; Use a local attack point only when several defenders are already
  ;; touching a group of visible workers. Ignore lone scouts and decoys.
  (and (frame-perception? fp)
       (>= (length visible) 3)
       (andmap (lambda (e) (memq (canon-unit-sym e) '(probe scv drone))) visible)
       (let ()
         (define tags (for/seteqv ([e (in-list visible)]) (hash-ref e 'id 0)))
         (define (rusher? e)
           (and (fp-entry-true-worker? e) (not (fp-entry-hallucination? e))
                (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1)
                (set-member? tags (fp-entry-tag e))))
         (define grid (frame-perception-enemy-ground-grid fp))
         (define (contact-at x y)
           (define near (fp-grid-nearest grid x y melee-contact-radius
                                         #:include-bldgs? #f #:pred rusher?))
           (and near
                (>= (fp-grid-count-within grid (fp-entry-x near) (fp-entry-y near)
                                          2.25 ; physics: three worker diameters
                                          #:include-bldgs? #f #:pred rusher?)
                    3)
                (>= (for/sum ([w (in-list defenders)])
                      (if (<= (dist2d (fp-entry-x near) (fp-entry-y near)
                                      (hash-ref w 'x +inf.0) (hash-ref w 'y +inf.0))
                              melee-contact-radius)
                          1 0))
                    2)
                (fp-entry-unit near)))
         ;; Late miners can pull the average away from the front line.
         ;; Retry once, keeping the same contact and visibility checks.
         (or (contact-at cx cy)
             (and (>= (length defenders) 3)
                  (at-worker-median defenders contact-at))))))

;; Aim at an occupied position in the main group. A command tied to one
;; wounded worker ends when it dies and follows it if it runs past the pack.
(define (worker-rush-contact fp visible)
  (and (frame-perception? fp)
       (>= (length visible) 3) ; physics: require a group, not a pair of scouts
       (andmap (lambda (e) (memq (canon-unit-sym e) '(probe scv drone))) visible)
       (let ()
         (define n (length visible))
         (define tags (for/seteqv ([e (in-list visible)]) (hash-ref e 'id 0)))
         (define (majority-at cx cy)
           (define center
             (argmin (lambda (e) (dist2d cx cy (hash-ref e 'x) (hash-ref e 'y))) visible))
           (define nearby
             (fp-grid-count-within
              (frame-perception-enemy-ground-grid fp)
              (hash-ref center 'x) (hash-ref center 'y)
              2.25 ; physics: three worker diameters at radius 0.375
              #:include-bldgs? #f
              #:pred (lambda (ee) (set-member? tags (fp-entry-tag ee)))))
           (and (>= nearby 3) (> (* 2 nearby) n) center))
         (define-values (sx sy)
           (for/fold ([sx 0.0] [sy 0.0]) ([e (in-list visible)])
             (values (+ sx (hash-ref e 'x)) (+ sy (hash-ref e 'y)))))
         ;; A few distant workers can shift the mean onto an isolated scout.
         ;; Retry at the coordinate medians, still requiring a local majority.
         (or (majority-at (/ sx n) (/ sy n))
             (at-worker-median visible majority-at)))))

(define (step-cohesive-worker-rush-surround!
         #:perception [fp #f]
         #:frame frame
         #:race race
         #:base-x base-x
         #:base-y base-y
         #:l2s l2s
         #:workers workers
         #:workers-by-id workers-by-id
         #:leased-def-worker-tags leased-def-worker-tags
         #:eff-in-base-enemies eff-in-base-enemies
         #:prepool-open-ang prepool-open-ang
         #:def-worker-min-hp-now def-worker-min-hp-now
         #:eff-pre-combat-wr-leash-r eff-pre-combat-wr-leash-r
         #:worker-within-th-plateau-leash? worker-within-th-plateau-leash?
         #:def-worker-base-eligible? def-worker-base-eligible?
         #:zerg-prepool-surround-fight? zerg-prepool-surround-fight?
         #:prepool-pure-wr-surround-override? prepool-pure-wr-surround-override?
         #:prepool-surround-min-batch-n prepool-surround-min-batch-n
         #:pre-combat-worker-rush? pre-combat-worker-rush?
         #:early-proxy-cannon-pull? early-proxy-cannon-pull?
         #:lone-worker-harass-only? lone-worker-harass-only?
         #:builder-contact? [guard? #f]
         #:vp-fix-ready? fixed?
         #:free-camera? [free-camera? #f]
         #:eff-cam-x eff-cam-x
         #:eff-cam-y eff-cam-y
         #:post-gather-guard-loops [post-gather-guard-loops (SC2-SECONDS->FRAMES 0.89)]) ; physics: 20f (0.89s) FP-4b post-gather guard
  (define vp-fix-ready? (or free-camera? fixed?))
  (define injured-wset (mutable-seteqv))
  (define out-intents '())
  (define out-cam-bids '())
  (define standard-surround?
    (and pre-combat-worker-rush?
         (not early-proxy-cannon-pull?)
         (not lone-worker-harass-only?)
         (>= (length leased-def-worker-tags) 6) ; pro-data: mass worker defense (#5198868)
         (pair? eff-in-base-enemies)
         ;; A completed Pool can still leave the Drones fighting alone
         ;; while the first Zerglings morph. Keep the pull together.
         (or (memq race '(Terran Protoss))
             (and (eq? race 'Zerg) (frame-perception? fp)
                  (positive? (fp-ally-count fp 'spawning-pool))
                  (andmap (lambda (e) (memq (canon-unit-sym e) '(probe scv drone)))
                          eff-in-base-enemies)))))
  ;; 1. Peel back injured defending workers via batched MOVE (16) away from rushers
  (when (or zerg-prepool-surround-fight? standard-surround?)
    (define inj-ws
      (filter (lambda (w)
                (and (def-worker-base-eligible? w #:allow-low-hp? #t)
                     (<= (rec-total-hp-sh w) def-worker-min-hp-now) ; pro-data: injured defender peels back cleanly
                     (worker-within-th-plateau-leash? w eff-pre-combat-wr-leash-r)))
              workers))
    (for ([w (in-list inj-ws)]) (set-add! injured-wset (hash-ref w 'id 0)))
    (define on-vp-inj
      (if vp-fix-ready?
          (filter (lambda (w)
                    (in-viewport-box? free-camera? eff-cam-x eff-cam-y
                                      (safe-fl (hash-ref w 'x base-x) base-x)
                                      (safe-fl (hash-ref w 'y base-y) base-y)
                                      22.5 15.0)) ; physics: 22.5x15.0 inner viewport margin
                  inj-ws)
          '()))
    (define last-inj-f (hash-ref l2s 'v2-prepool-inj-pull-frame -1000)) ; governor-param: -1000 initial frame
    (when (and (pair? on-vp-inj)
               (pair? eff-in-base-enemies)
               (>= (- frame (if (< frame last-inj-f) -1000 last-inj-f))
                   (SC2-SECONDS->FRAMES 1.07))) ; governor-param: 24f (~1.07s) injured worker peel cadence
      (define ne (exact->inexact (max 1 (length eff-in-base-enemies))))
      (define rcx (/ (for/sum ([e (in-list eff-in-base-enemies)]) (safe-fl (hash-ref e 'x base-x) base-x)) ne))
      (define rcy (/ (for/sum ([e (in-list eff-in-base-enemies)]) (safe-fl (hash-ref e 'y base-y) base-y)) ne))
      (define away-ang
        (if (> (dist2d base-x base-y rcx rcy) 0.5)
            (atan (- base-y rcy) (- base-x rcx))
            prepool-open-ang))
      (define (escape-axis target center inset)
        (if free-camera? target (max (- center inset) (min (+ center inset) target))))
      (define safe-x (escape-axis (+ base-x (* 7.5 (cos away-ang))) eff-cam-x 10.5)) ; physics: 7.5t backoff
      (define safe-y (escape-axis (+ base-y (* 7.5 (sin away-ang))) eff-cam-y 6.8))
      (hash-set! l2s 'v2-prepool-inj-pull-frame frame)
      (set! out-intents
            (cons (make-mld-intent #:source 'macro-scout #:priority 1 #:squad-or-group-id 'home-defense
                                   #:unit-tags (map (lambda (w) (hash-ref w 'id 0)) on-vp-inj)
                                   #:ability-id 16 #:target-kind 'point ; physics: AbilityId.MOVE = 16
                                   #:target-x safe-x #:target-y safe-y)
                  out-intents))))

  ;; 2. Cohesive batched ATTACK (23) with FP-4b post-gather STOP (4) synchronization
  (define forced-zerg-surround?
    (and zerg-prepool-surround-fight?
         (not prepool-pure-wr-surround-override?)
         (not early-proxy-cannon-pull?)
         (not lone-worker-harass-only?)))
  (define min-batch-n
    (cond
      [guard? 1] ; physics: send the available escort even with only one free miner
      [prepool-pure-wr-surround-override?
       ;; As the rush thins, mining may reclaim part of the original
       ;; surround. Send the entire remaining lease if it can still
       ;; match the attackers. Keep the normal minimum for larger waves.
       (min prepool-surround-min-batch-n
            (max (length leased-def-worker-tags) (length eff-in-base-enemies)))]
      [forced-zerg-surround?
       (min 4 (max 1 (length leased-def-worker-tags)))] ; physics: >=4 (or all remaining) cornered Zerg Drones stand-and-fight cohesively (#5201866)
      [else 6])) ; pro-data: >=6 healthy defenders for a standard surround
  (define cohesive-active?
    (and (or guard? prepool-pure-wr-surround-override? forced-zerg-surround? standard-surround?)
         (>= (length leased-def-worker-tags) min-batch-n)
         (pair? eff-in-base-enemies)))
  (when cohesive-active?
    (define sur-wrecs
      (filter (lambda (w) (not (set-member? injured-wset (hash-ref w 'id 0))))
              (filter-map (lambda (wid) (hash-ref workers-by-id wid #f)) leased-def-worker-tags)))
    (when (>= (length sur-wrecs) min-batch-n)
      (define nsw (exact->inexact (length sur-wrecs)))
      (define dcx (/ (for/sum ([w (in-list sur-wrecs)]) (safe-fl (hash-ref w 'x base-x) base-x)) nsw))
      (define dcy (/ (for/sum ([w (in-list sur-wrecs)]) (safe-fl (hash-ref w 'y base-y) base-y)) nsw))
      (define nse (exact->inexact (length eff-in-base-enemies)))
      (define ecx (/ (for/sum ([e (in-list eff-in-base-enemies)]) (safe-fl (hash-ref e 'x base-x) base-x)) nse))
      (define ecy (/ (for/sum ([e (in-list eff-in-base-enemies)]) (safe-fl (hash-ref e 'y base-y) base-y)) nse))
      (set! out-cam-bids
            (cons (mld-camera-spec 'home-defense (* 0.5 (+ dcx ecx)) (* 0.5 (+ dcy ecy)) 1.18 #t 12) ; governor-param: 1.18 surround viewport hold
                  out-cam-bids))
      (define on-vp-sur
        (if vp-fix-ready?
            (filter (lambda (w)
                      (in-viewport-box? free-camera? eff-cam-x eff-cam-y
                                        (safe-fl (hash-ref w 'x base-x) base-x)
                                        (safe-fl (hash-ref w 'y base-y) base-y)
                                        22.5 15.0)) ; physics: 22.5x15.0 inner viewport margin
                    sur-wrecs)
            '()))
      (define last-gather-ht (hash-ref l2s 'v2-worker-last-wire-gather-ht #f))
      (define recent-gather-wrecs
        (if (hash? last-gather-ht)
            (filter (lambda (w)
                      (define wid (hash-ref w 'id 0))
                      (define lgf (hash-ref last-gather-ht wid -1000))
                      (and (<= lgf frame)
                           (<= (- frame lgf) post-gather-guard-loops))) ; physics: <=20f FP-4b post-gather guard
                    on-vp-sur)
            '()))
      (cond
        ;; FP-4b Guard Synchronization (#5197580, #5198868, #5198874):
        ;; Never emit >=3-worker ATTACK while >=3 defenders sit inside the 20f post-gather window
        ;; (which selection-batcher would trim to 2 suicide attackers). Issue STOP (4) once to halt
        ;; mining cleanly without MOVE (16), then strike as one full 10..14-worker batch on frame >20!
        [(>= (length recent-gather-wrecs) 3) ; physics: >=3 recent-gather workers triggers FP-4b trim if attacked now
         (define last-stop-f (hash-ref l2s 'v2-wr-surround-stop-frame -1000))
         (define still-gathering-tags
           (for/list ([w (in-list recent-gather-wrecs)]
                      #:when (memv (safe-int (hash-ref w 'order-ability-id 0) 0)
                                   '(166 167 295 296 298 299 1183 1184 3666 3667)))
             (hash-ref w 'id 0)))
         (when (and (pair? still-gathering-tags)
                    (>= (- frame (if (< frame last-stop-f) -1000 last-stop-f))
                        (SC2-SECONDS->FRAMES 0.71))) ; governor-param: 16f (~0.71s) STOP debounce
           (hash-set! l2s 'v2-wr-surround-stop-frame frame)
           (set! out-intents
                 (cons (make-mld-intent #:source 'tactical-viewport #:priority 1 #:squad-or-group-id 'home-defense
                                        #:unit-tags still-gathering-tags
                                        #:ability-id 4 #:target-kind 'none) ; physics: AbilityId.STOP = 4 sheds Gather cleanly
                       out-intents)))]
        [else
         ;; A larger rush can arrive just after a builder calls for help.
         (define attack-key (if guard? 'v2-builder-guard-atk-frame 'v2-prepool-sur-chase-atk-frame))
         (define last-sur-f (hash-ref l2s attack-key -1000))
         (when (and (>= (length on-vp-sur) min-batch-n)
                    (>= (- frame (if (< frame last-sur-f) -1000 last-sur-f))
                        (SC2-SECONDS->FRAMES 0.71))) ; governor-param: 16f (~0.71s) batched surround attack cadence
           (define on-vp-es
             (filter (lambda (e)
                       (and (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                            (in-viewport-box? free-camera? eff-cam-x eff-cam-y (hash-ref e 'x) (hash-ref e 'y)
                                              22.5 15.0))) ; physics: on-screen target margin
                     eff-in-base-enemies))
           (when (or guard? (pair? on-vp-es))
             ;; Attack the contact point even at an outer wall. A unit
             ;; target would take the miners after a retreating scout.
             (define contact
               (or (and guard? (car eff-in-base-enemies))
                   (worker-rush-melee fp on-vp-es on-vp-sur dcx dcy)
                   (worker-rush-contact fp on-vp-es)))
             (define target
               (or contact
                   (argmin (lambda (e)
                             (+ (* 10.0 (rec-total-hp-sh e)) ; physics: focus the weakest isolated rusher
                                (dist2d dcx dcy (hash-ref e 'x) (hash-ref e 'y))))
                           on-vp-es)))
             (define tag (if contact 0 (safe-int (hash-ref target 'id 0) 0)))
             (hash-set! l2s attack-key frame)
             (set! out-intents
                   (cons (make-mld-intent
                          #:source 'tactical-viewport #:priority 1 #:squad-or-group-id 'home-defense
                          #:unit-tags (map (lambda (w) (hash-ref w 'id 0)) on-vp-sur)
                          #:ability-id 23 ; physics: ATTACK at a position or a specific unit
                          #:target-kind (if (> tag 0) 'unit 'point) #:target-unit-tag tag
                          #:target-x (safe-fl (hash-ref target 'x) ecx)
                          #:target-y (safe-fl (hash-ref target 'y) ecy))
                         out-intents))))])))
  (worker-rush-surround-result
   injured-wset
   (or guard? prepool-pure-wr-surround-override? forced-zerg-surround? standard-surround?)
   out-intents
   out-cam-bids))

;; For enemies at least as fast as a worker, the distance to the moving
;; group minus enemy travel can only decrease. Test the end of the first
;; move interval and allow the group to run away from pursuers behind it.
(define (make-intercept-check worker raiders sx sy retry-sec)
  (define speed (hash-ref (sc2-unit-combat-stats worker) 'speed))
  (define threats
    (for/list ([e (in-list raiders)]
               #:do [(define sym (canon-unit-sym e))]
               #:when (or (melee-raider? sym) (faster-ranged-raider? e))
               #:do [(define stats (sc2-unit-combat-stats sym))
                     (define pursuit-speed (raider-speed e sym stats))]
               #:when (>= pursuit-speed speed))
      (vector (- (hash-ref e 'x) sx) (- (hash-ref e 'y) sy) pursuit-speed
              (+ (unit-collision-radius sym) (unit-collision-radius worker)
                 (hash-ref stats 'ground-range))
              (melee-raider? sym))))
  ;; A ranged formation can span both sides of a perpendicular exit.
  ;; Check its advance as a group. The route check still tests every
  ;; unit's current range, and each melee unit can block the path.
  (define-values (rx ry)
    (for/fold ([x 0.0] [y 0.0]) ([th (in-list threats)] #:unless (vector-ref th 4))
      (values (+ x (vector-ref th 0)) (+ y (vector-ref th 1)))))
  (and (pair? threats) (positive? speed)
       (lambda (x y)
         (define dx (- x sx))
         (define dy (- y sy))
         (define d (sqrt (+ (sqr dx) (sqr dy))))
         (define t (min retry-sec (/ d speed)))
         (define fraction (if (zero? d) 0.0 (/ (* speed t) d)))
         (define toward-pack? (positive? (+ (* rx dx) (* ry dy))))
         (for/or ([threat (in-list threats)])
           (define ex (vector-ref threat 0))
           (define ey (vector-ref threat 1))
           (and (or (vector-ref threat 4) toward-pack?)
                (positive? (+ (* ex dx) (* ey dy)))
                (<= (dist2d ex ey (* dx fraction) (* dy fraction))
                    (+ (* t (vector-ref threat 2)) (vector-ref threat 3))))))))

;; -----------------------------------------------------------------------------
;; Main Mineral-Line Raid Evacuation, Mine Quarantine, Effect-Circle Dodge &
;; Pre-Breach Wall Evacuation Step
;; -----------------------------------------------------------------------------
(define (step-mineral-line-defense!
         #:frame frame
         #:race race
         #:enemy-race [enemy-race 'Unknown]
         #:base-x base-x
         #:base-y base-y
         #:perception step-fp
         #:effects [raw-effects '()]
         #:siege-zones [siege-zones null]
         #:minimap-coordinate [minimap-coordinate round]
         #:cannon-hazards [cannon-hazards (home-cannon-hazards step-fp)]
         #:l2s raid-evac-l2s
         #:cold-init-or-rewind? cold-init-or-rewind?
         #:synth-snapshot-jump? synth-snapshot-jump?
         #:dead-tags dead-tags-top
         #:ally-dmg-frame-ht ally-dmg-frame-ht
         #:workers workers
         #:workers-by-id workers-by-id
         #:non-tumor-ally-bldgs non-tumor-ally-bldgs
         #:ally-units ally-units
         #:enemy-units enemy-units
         #:enemy-bldgs enemy-bldgs
         #:step-mps step-mps
         #:legal-mineral? [legal-mineral? #f]
         #:claimed-builders claimed-builders
         #:leased-def-set leased-def-set
         #:proxy-wset-all proxy-wset-all
         #:ret-wht ret-wht
         #:rel-def-ht rel-def-ht
         #:active-scout-wid-now active-scout-wid-now
         #:pending-scout-wid pending-scout-wid
         #:pre-combat-worker-rush? pre-combat-worker-rush?
         #:active-worker-rush-hold? active-worker-rush-hold?
         #:zerg-prepool-kite-preserve? zerg-prepool-kite-preserve?
         #:prepool-pure-wr-surround-override? prepool-pure-wr-surround-override?
         #:zero-econ-last-stand? zero-econ-last-stand?
         #:eff-home-def-sup eff-home-def-sup
         #:active-nuke-pts active-nuke-pts
         #:map-grids map-grids
         #:vp-fix-raid? fixed?
         #:free-camera? [free-camera? #f]
         #:eff-cam-x eff-cam-x
         #:eff-cam-y eff-cam-y
         #:combat-unit-record? combat-unit-record?)
  (define vp-fix-raid? (or free-camera? fixed?))
  ;; Score weapons against the workers on the ground. Transports, mines
  ;; and spell effects retain their separate warning and evacuation rules.
  (define (worker-combat-threat? unit sym)
    (and (combat-unit-record? unit #t) (not (air-only-weapons? sym))))
  (define raid-evac-state-ht
    (hash-ref! raid-evac-l2s 'v2-raid-evac-state-ht (lambda () (make-hasheqv))))
  (define raid-evac-worker-ht
    (hash-ref! raid-evac-l2s 'v2-raid-evac-worker-ht (lambda () (make-hasheqv))))
  (define effect-dodge-ht
    (hash-ref! raid-evac-l2s 'v2-effect-circle-dodge-ht (lambda () (make-hasheqv))))
  (define mine-quarantine-ht
    (hash-ref! raid-evac-l2s 'v2-mine-quarantine-ht (lambda () (make-hasheqv))))
  (define dropship-near-th-ht
    (hash-ref! raid-evac-l2s 'v2-recent-dropship-near-th-ht (lambda () (make-hasheqv))))
  (define prev-raid-evac-f (hash-ref raid-evac-l2s 'v2-raid-evac-last-frame -1000)) ; governor-param: -1000 initial sentinel
  (when (or cold-init-or-rewind? (< frame prev-raid-evac-f))
    (hash-clear! raid-evac-state-ht)
    (hash-clear! raid-evac-worker-ht)
    (hash-clear! effect-dodge-ht)
    (hash-clear! mine-quarantine-ht)
    (hash-clear! dropship-near-th-ht))
  (hash-set! raid-evac-l2s 'v2-raid-evac-last-frame frame)

  (define-values (effects friendly-scan-circles) (extract-mineral-effect-circles raw-effects step-fp))
  (define hostile-effect-circles (append effects cannon-hazards))
  (define zoned-keepout-circles (patch-keepouts hostile-effect-circles))

  ;; Track recent allied worker deaths (48f / ~2.14s TTL) for immediate first-death evac & mine splash signature
  (define prev-worker-pos-ht
    (hash-ref! raid-evac-l2s 'v2-raid-prev-worker-pos-ht (lambda () (make-hasheqv))))
  (when (or cold-init-or-rewind? (< frame prev-raid-evac-f))
    (hash-clear! prev-worker-pos-ht)
    (hash-set! raid-evac-l2s 'v2-recent-worker-death-sites '()))
  (define recent-worker-death-sites
    (let* ([kept
            (filter (lambda (v)
                      (and (vector? v)
                           (>= frame (vector-ref v 2))
                           (<= (- frame (vector-ref v 2)) (SC2-SECONDS->FRAMES 2.14)))) ; physics: <=48f (~2.14s) worker-death window
                    (hash-ref raid-evac-l2s 'v2-recent-worker-death-sites '()))]
           [missing-workers
            (if cold-init-or-rewind?
                '()
                (for/fold ([macc '()]) ([(pwid pvec) (in-hash prev-worker-pos-ht)])
                  (if (hash-has-key? workers-by-id pwid)
                      macc
                      (cons (cons pwid pvec) macc))))])
      (if (null? missing-workers)
          kept
          (let ([own-gas-pts
                 (for/list ([ab (in-list non-tumor-ally-bldgs)]
                            #:when (and (hash? ab)
                                        (real? (hash-ref ab 'x #f))
                                        (real? (hash-ref ab 'y #f))
                                        (memq (canon-struct-sym ab)
                                              '(refinery assimilator extractor refinery-rich assimilator-rich extractor-rich))))
                   (cons (safe-fl (hash-ref ab 'x 9999.0) 9999.0)
                         (safe-fl (hash-ref ab 'y 9999.0) 9999.0)))]
                [new-morph-bldg-pts
                 (if (eq? race 'Zerg)
                     (for/list ([ab (in-list non-tumor-ally-bldgs)]
                                #:when (and (hash? ab)
                                            (real? (hash-ref ab 'x #f))
                                            (real? (hash-ref ab 'y #f))
                                            (< (safe-fl (hash-ref ab 'build-progress 1.0) 1.0) 0.25))) ; physics: <0.25 fresh Zerg morph
                       (cons (safe-fl (hash-ref ab 'x 9999.0) 9999.0)
                             (safe-fl (hash-ref ab 'y 9999.0) 9999.0)))
                     '())]
                [evac-enemy-grid (frame-perception-enemy-all-grid step-fp)])
            (for/fold ([acc kept]) ([mp (in-list missing-workers)])
              (define pwid (car mp))
              (define pvec (cdr mp))
              (define pwx (vector-ref pvec 0))
              (define pwy (vector-ref pvec 1))
              (define pwf (vector-ref pvec 2))
              (define explicit-dead? (set-member? dead-tags-top pwid))
              (define near-morph?
                (and (pair? new-morph-bldg-pts)
                     (ormap (lambda (pt) (<= (dist2d pwx pwy (car pt) (cdr pt)) 2.5)) new-morph-bldg-pts))) ; physics: <=2.5t Drone morph
              (define near-gas?
                (and (pair? own-gas-pts)
                     (ormap (lambda (pt) (<= (dist2d pwx pwy (car pt) (cdr pt)) 3.5)) own-gas-pts))) ; physics: <=3.5t inside gas geyser
              (define enemy-threat-near-16t?
                (fp-grid-ormap-within
                 evac-enemy-grid pwx pwy 16.0 ; physics: <=16.0t enemy combat or transport threat near death site
                 (lambda (ee _d2)
                   (define eu (fp-entry-unit ee))
                   (and (hash? eu)
                        (not (rec-hallucination? eu))
                        (or (worker-combat-threat? eu (canon-unit-sym eu))
                            (memq (canon-unit-sym eu) '(medivac warp-prism warp-prism-phasing overlord-transport
                                                        widow-mine widow-mine-burrowed)))))
                 #:include-bldgs? #f))
              (if (and (not near-morph?)
                       (or explicit-dead?
                           (and (not synth-snapshot-jump?)
                                (<= (- frame pwf) (SC2-SECONDS->FRAMES 2.85)) ; physics: <=64f contiguous step window
                                (not near-gas?)
                                enemy-threat-near-16t?)))
                  (cons (vector pwx pwy frame) acc)
                  acc))))))
  (hash-set! raid-evac-l2s 'v2-recent-worker-death-sites recent-worker-death-sites)
  (when (or cold-init-or-rewind? (< frame prev-raid-evac-f) (null? recent-worker-death-sites))
    (hash-remove! raid-evac-l2s 'air-rotation))
  ;; Remember the two exits tried from a stuck worker's position. Both
  ;; must come from admitted moves. A change of position or raid drops
  ;; the history, so a worker can use a clear route again after moving.
  (define attempts (hash-ref! raid-evac-l2s 'raid-move-origins make-hasheqv))
  ;; A worker can leave its origin and then get pinned at the exit.
  ;; Carry the sample forward only while following the same issued move.
  (define previous-crossings (hash-ref raid-evac-l2s 'raid-crossings #hasheqv()))
  ;; A proposal alone cannot authorize a crossing. Match it against the
  ;; exact per-worker commit from the governor and the observed order.
  (define previous-departures (hash-ref raid-evac-l2s 'shelter-departures #hasheqv()))
  (define departures (make-hasheqv))
  (hash-set! raid-evac-l2s 'shelter-departures departures)
  (define crossings (make-hasheqv))
  (hash-set! raid-evac-l2s 'raid-crossings crossings)
  (define (pinned? wid order x y w)
    (define prior (hash-ref previous-crossings wid #f))
    (define sample
      (if (and prior (eq? order (crossing-sample-order prior))
               (<= (dist2d x y (crossing-sample-x prior) (crossing-sample-y prior))
                   (* 2.0 (unit-collision-radius (canon-unit-sym w))))) ; physics: one worker diameter
          prior
          (crossing-sample order x y frame)))
    (hash-set! crossings wid sample)
    (>= (- frame (crossing-sample-frame sample)) (SC2-SECONDS->FRAMES worker-retry-sec)))
  (define (at-origin? w attempt)
    (define origin (escape-attempt-origin attempt))
    (<= (dist2d (hash-ref w 'x) (hash-ref w 'y) (vector-ref origin 0) (vector-ref origin 1))
        (unit-collision-radius (canon-unit-sym w))))
  (for ([(wid attempt) (in-hash attempts)])
    (define w (hash-ref workers-by-id wid #f))
    (unless (and w (hash-has-key? raid-evac-worker-ht wid) (at-origin? w attempt))
      (hash-remove! attempts wid)))
  (for ([(wid order) (in-hash raid-evac-worker-ht)]
        #:when (and (>= prev-raid-evac-f 0) (= (vector-ref order 1) prev-raid-evac-f))
        #:do [(define origin (hash-ref prev-worker-pos-ht wid #f))]
        #:when origin)
    (define old (hash-ref attempts wid #f))
    (define previous (and old (escape-attempt-order old)))
    (hash-set! attempts wid
               (escape-attempt order origin
                               (and previous (= (vector-ref previous 0) (vector-ref order 0)) previous))))
  (hash-clear! prev-worker-pos-ht)
  (for ([w (in-list workers)] #:when (hash? w))
    (define wid (hash-ref w 'id 0))
    (when (and (> wid 0) (real? (hash-ref w 'x #f)) (real? (hash-ref w 'y #f)))
      (hash-set! prev-worker-pos-ht wid
                 (vector (safe-fl (hash-ref w 'x base-x) base-x)
                         (safe-fl (hash-ref w 'y base-y) base-y)
                         frame))))

  (define raid-evac-active-wset (mutable-seteqv))
  (define cleared-raid-halls (seteqv))
  (define out-intents '())
  (define out-cam-bids '())
  (define out-raid-commits '())
  (define stranded-lines '())
  (define out-effect-commits '())
  (define quarantined-th-tags '())
  (define quarantine-pts '())

  (define allow-raid-evac?
    (and (not pre-combat-worker-rush?)
         (not active-worker-rush-hold?)
         (not zerg-prepool-kite-preserve?)
         (not zero-econ-last-stand?)
         (pair? workers)))

  (unless allow-raid-evac?
     (hash-clear! raid-evac-state-ht)
     (hash-clear! raid-evac-worker-ht)
     (when (null? cannon-hazards) (hash-clear! effect-dodge-ht)))
  ;; A separate worker rush must not strand miners under a Cannon.
  ;; Keep the base evacuation disabled and move only unassigned workers.
  (when (or allow-raid-evac? (pair? cannon-hazards))
     (define ready-gnd-ths
       (filter (lambda (th)
                 (and (hash? th)
                      (> (hash-ref th 'id 0) 0)
                      (>= (safe-fl (hash-ref th 'build-progress 1.0) 1.0) 0.85) ; pro-data: >=0.85 nearly-ready TownHall
                      (not (eq? (hash-ref th 'flying? #f) #t))
                      (not (eq? (hash-ref th 'is-flying #f) #t))
                      (real? (hash-ref th 'x #f))
                      (real? (hash-ref th 'y #f))))
               (frame-perception-ally-ths step-fp)))
     (define (completed-hall? th)
       (>= (safe-fl (hash-ref th 'build-progress 1.0) 1.0) SC2-BUILD-COMPLETE-PROGRESS))
     (define peaceful-mineral-lines?
       (and (hash-empty? raid-evac-state-ht)
            (hash-empty? raid-evac-worker-ht)
            (hash-empty? effect-dodge-ht)
            (hash-empty? mine-quarantine-ht)
            (hash-empty? dropship-near-th-ht)
            (null? hostile-effect-circles)
            (null? active-nuke-pts)
            (null? recent-worker-death-sites)
            (null? (frame-perception-enemy-cloaked-or-burrowed step-fp))
            (let ([eg0 (frame-perception-enemy-all-grid step-fp)])
              (not (for/or ([th (in-list ready-gnd-ths)])
                     (fp-grid-ormap-within
                      eg0
                      (safe-fl (hash-ref th 'x 0.0) 0.0)
                      (safe-fl (hash-ref th 'y 0.0) 0.0)
                      28.0 ; physics: >=28.0t exceeds all mineral-line raid/siege/dropship prepull horizons
                      (lambda (_ee _d2) #t)))))))
     (when (and allow-raid-evac? (not peaceful-mineral-lines?))
     (define grounded-th-cnt (length ready-gnd-ths))
     (define group-retry-sec 2.14) ; governor-param: reissue an active group move after 48 loops
     (define single-line? (<= grounded-th-cnt 1)) ; pro-data: W58-P0-1D never full-evac 1-base mineral line
     (define live-th-ids
       (for/seteqv ([th (in-list ready-gnd-ths)]) (hash-ref th 'id 0)))
     (define allow-gnd-raid-evac?
       (or (>= frame (SC2-SECONDS->FRAMES 180.0)) ; pro-data: >=3:00 (4032f) post-early-rush ground raid evacuation
           (>= grounded-th-cnt 2) ; physics: >=2 bases midgame raid pull
           (>= eff-home-def-sup 4.0))) ; physics: >=4.0 combat supply
     (define dropship-prepull-window?
       (>= frame (SC2-SECONDS->FRAMES 195.0))) ; pro-data: >=3:15 (4368f) Medivac/WarpPrism mine/hellion/adept drop window (#5193731)
     (define adept-shade-window?
       (and (>= frame (SC2-SECONDS->FRAMES 180.0))
            (<= frame (SC2-SECONDS->FRAMES 420.0)))) ; pro-data: 3:00..7:00 Adept-Shade mineral-line raid window
     (define early-mid-lr-evac-window?
       (>= frame (SC2-SECONDS->FRAMES 210.0))) ; pro-data: >=3:30 (4704f) long-range siege/capital raider evac window
     (define midlate-univ-evac-window?
       (>= frame (SC2-SECONDS->FRAMES 270.0))) ; pro-data: >=4:30 (6048f) universal mid/late raid evacuation

     (define (adept-shade-rec? e)
       (and (hash? e)
            (not (rec-hallucination? e))
            (or (eq? (canon-unit-sym e) 'adept-phase-shift)
                (= (safe-int (hash-ref e 'unit-type 0) 0) 801)))) ; sc2-constant: UnitType 801 = AdeptPhaseShift
     (define enemy-adept-shades
       (if adept-shade-window? (filter adept-shade-rec? enemy-units) '()))
     (define enemy-auto-turrets-midlate
       (if midlate-univ-evac-window?
           (filter (lambda (b) (and (hash? b) (eq? (canon-unit-sym b) 'auto-turret))) enemy-bldgs)
           '()))
     (define cloaked-or-burrowed-enemies
       (frame-perception-enemy-cloaked-or-burrowed step-fp))

     ;; Allied detection coverage check for clearing burrowed Widow Mine quarantine (#5193731)
     (define ally-detector-pts
       (append
        (for/list ([du (in-list (frame-perception-ally-detectors step-fp))]
                   #:when (and (hash? du) (real? (hash-ref du 'x #f)) (real? (hash-ref du 'y #f))))
          (vector (safe-fl (hash-ref du 'x 0.0) 0.0)
                  (safe-fl (hash-ref du 'y 0.0) 0.0)
                  10.5)) ; physics: 11.0t Observer/Overseer/Raven detection radius (10.5t conservative margin)
        (for/list ([ab (in-list non-tumor-ally-bldgs)]
                   #:when (and (hash? ab)
                               (>= (safe-fl (hash-ref ab 'build-progress 1.0) 1.0) SC2-BUILD-COMPLETE-PROGRESS)
                               (memq (canon-struct-sym ab) '(photon-cannon missile-turret spore-crawler))
                               (real? (hash-ref ab 'x #f)) (real? (hash-ref ab 'y #f))))
          (vector (safe-fl (hash-ref ab 'x 0.0) 0.0)
                  (safe-fl (hash-ref ab 'y 0.0) 0.0)
                  10.5)) ; physics: 11.0t static turret/cannon/spore detection radius
        friendly-scan-circles))
     (define (point-covered-by-ally-detection? px py)
       (for/or ([dv (in-list ally-detector-pts)])
         (<= (dist2d px py (vector-ref dv 0) (vector-ref dv 1))
             (vector-ref dv 2))))

     (define (widow-mine-sym? esym)
       (memq esym '(widow-mine widow-mine-burrowed)))
     (define (dropship-raid-sym? esym)
       (memq esym '(medivac warp-prism warp-prism-phasing overlord-transport)))
     (define (long-range-air-raid-sym? esym)
       (memq esym '(tempest battlecruiser liberator liberator-ag brood-lord)))
     (define (long-range-gnd-raid-sym? esym)
       (memq esym '(siege-tank-sieged siege-tank colossus cyclone
                    lurker lurker-mp lurker-burrowed lurker-mp-burrowed)))
     (define (long-range-raid-sym? esym)
       (or (long-range-air-raid-sym? esym) (long-range-gnd-raid-sym? esym)))
     (define (raid-air-sym? esym)
       (memq esym '(oracle banshee mutalisk liberator liberator-ag void-ray voidray warp-prism-phasing)))
     (define (raid-gnd-sym? esym)
       (memq esym '(stalker hellion hellbat adept adept-phase-shift marine reaper dark-templar
                    widow-mine widow-mine-burrowed
                    lurker lurker-mp lurker-burrowed lurker-mp-burrowed)))
     (define (univ-hostile-raider? e esym)
       (and (hash? e)
            (not (rec-hallucination? e))
            (or (worker-combat-threat? e esym)
                (widow-mine-sym? esym)
                (memq esym '(auto-turret locust locust-mp locust-mp-flying broodling)))))
     (define (univ-raider-supply esym)
       (cond
         [(widow-mine-sym? esym) 3.0] ; physics: 1 Widow Mine (125+40 AoE splash) carries >=3.0 worker-lethal supply weight (#5193731)
         [(eq? esym 'auto-turret) 2.0] ; physics: Raven Auto-Turret worker-killer supply equivalent
         [(memq esym '(locust locust-mp locust-mp-flying)) 1.0]
         [(eq? esym 'broodling) 0.5]
         ;; The production cost of a Zergling is for two. Count individuals on the field.
         [else (max 0.5 (sc2-unit-on-field-supply esym))]))
     (define (raid-unit-val esym)
       (cond
         [(widow-mine-sym? esym) 325.0] ; physics: Widow Mine Sentinel Missile AoE worker threat value (#5193731)
         [(dropship-raid-sym? esym) 300.0] ; physics: incoming loaded drop-ship mineral-line threat weight
         [else
          (define val-sym (if (eq? esym 'adept-phase-shift) 'adept esym))
          (define cp (sc2-unit-total-cost-pair val-sym '(100 . 0)))
          (max 50.0 (+ (exact->inexact (car cp)) (* 1.5 (exact->inexact (cdr cp)))))]))
     (define (ally-aa-combat-sym? asym)
       (memq asym '(marine viking-fighter cyclone thor ghost widow-mine battlecruiser
                    queen hydralisk corruptor mutalisk
                    stalker phoenix void-ray archon carrier tempest sentry high-templar)))
     (define (ally-ranged-mine-clearer-sym? asym)
       ;; Units with >= 5.0 ground range capable of clearing detected Widow Mines outside 5.0t trigger
       (memq asym '(stalker immortal colossus disruptor tempest archon
                    marauder siege-tank siege-tank-sieged cyclone thor
                    hydralisk ravager lurker lurker-mp lurker-burrowed lurker-mp-burrowed brood-lord)))

     (define (base-under-mine-quarantine? tid)
       (pair? (hash-ref mine-quarantine-ht tid '())))

     ;; A reservation excludes the worker from ordinary jobs. Only a MOVE
     ;; verified at emission can replace its last command frame and point.
     (define (reserve-evac-worker! wid tid)
       (define prior (hash-ref raid-evac-worker-ht wid #f))
       (cond
         [(and prior (= tid (vector-ref prior 0))) (vector-ref prior 1)]
         [else
          (hash-set! raid-evac-worker-ht wid (vector tid -1000 #f #f))
          -1000]))

     (define (safer-adj-ths-for tid thx thy)
       (filter (lambda (oth)
                 (define otid (hash-ref oth 'id 0))
                 (define ox (safe-fl (hash-ref oth 'x base-x) base-x))
                 (define oy (safe-fl (hash-ref oth 'y base-y) base-y))
                 (and (not (= otid tid))
                      (not (hash-has-key? raid-evac-state-ht otid))
                      (not (base-under-mine-quarantine? otid))
                      (> (dist2d ox oy thx thy) 10.0) ; physics: >10.0t distinct adjacent base
                      (not (mineral-patch-in-hostile-effect-zone? ox oy zoned-keepout-circles))
                      (for/and ([p (in-list active-nuke-pts)])
                        (> (dist2d ox oy (car p) (cdr p)) 13.0)) ; physics: nuke keep-out
                      (not (fp-grid-ormap-within
                            raid-enemy-grid ox oy 15.0 ; physics: siege threat perimeter
                            (lambda (entry d2)
                              (define e (fp-entry-unit entry))
                              (define es (canon-unit-sym e))
                              (and (not (fp-entry-hallucination? entry))
                                   (or (long-range-raid-sym? es) (<= d2 (sqr 14.0))) ; physics: standard raid perimeter
                                   (or (worker-combat-threat? e es)
                                       (adept-shade-rec? e)
                                       (widow-mine-sym? es)
                                       (memq es '(auto-turret locust locust-mp locust-mp-flying broodling)))))
                            #:include-bldgs? #f))
                      (not (ormap (lambda (at)
                                    (<= (dist2d ox oy
                                                (safe-fl (hash-ref at 'x 9999.0) 9999.0)
                                                (safe-fl (hash-ref at 'y 9999.0) 9999.0))
                                        14.0))
                                  enemy-auto-turrets-midlate))))
               ready-gnd-ths))

     (define (release-raid-base-workers! tid)
       (hash-remove! raid-evac-state-ht tid)
       (for ([wid (in-list (hash-keys raid-evac-worker-ht))])
         (define rv (hash-ref raid-evac-worker-ht wid #f))
         (when (and (vector? rv) (= (vector-ref rv 0) tid))
           (hash-remove! raid-evac-worker-ht wid)
           (define w (hash-ref workers-by-id wid #f))
           (when (and w
                      (not (set-member? claimed-builders wid))
                      (not (set-member? leased-def-set wid))
                      (not (set-member? proxy-wset-all wid))
                      (not (hash-has-key? ret-wht wid)))
             (hash-set! rel-def-ht wid frame)))))

     (for ([old-tid (in-list (hash-keys raid-evac-state-ht))])
       (unless (set-member? live-th-ids old-tid)
         (release-raid-base-workers! old-tid)))
     (for ([old-tid (in-list (hash-keys mine-quarantine-ht))])
       (unless (set-member? live-th-ids old-tid)
         (hash-remove! mine-quarantine-ht old-tid)))

     (define base-meta-ht (make-hasheqv))
     (define patches-by-hall (make-hash))
     (define safe-arrivals (mutable-seteqv))
     (define split-evac (make-hasheqv))
     (define rotate-only (mutable-seteqv))
     (define hit-with-cover (make-hasheqv))
     (define prev-ret-f (hash-ref raid-evac-l2s 'v2-prev-retreating-frame -9999))
     (define prev-ret-set
       (and (<= 0 (- frame prev-ret-f) (SC2-SECONDS->FRAMES 1.43))
            (hash-ref raid-evac-l2s 'v2-prev-retreating-combat-tag-set #f)))
     (define raid-enemy-grid (frame-perception-enemy-all-grid step-fp))
     ;; Compare both shots at the aircraft's position. A tower across the
     ;; Town Hall can count toward local strength yet miss the entire raid.
     (define (unanswered-air-attack? e miners)
       (define es (canon-unit-sym e))
       (define stats (sc2-unit-combat-stats es))
       (define x (hash-ref e 'x))
       (define y (hash-ref e 'y))
       (define er (unit-collision-radius es))
       (define range (+ er (hash-ref stats 'ground-range)))
       (and (positive? (hash-ref stats 'ground-dps))
            (for/or ([w (in-list miners)])
              (<= (dist2d x y (hash-ref w 'x) (hash-ref w 'y))
                  (+ range (unit-collision-radius (canon-unit-sym w)))))
            (unanswered-aircraft? step-fp e x y er #:detected-at? point-covered-by-ally-detection?)))
     (define (recently-hit? w) (recent-damage? w frame ally-dmg-frame-ht))

     ;; When there is no safe second line, a miner can still take a
     ;; local step away from a melee attacker in contact. Keep the
     ;; single-base melee surround and its wound threshold intact.
     (define (threat-in-reach w [project? #f])
       (define wx (hash-ref w 'x))
       (define wy (hash-ref w 'y))
       (define wr (unit-collision-radius (canon-unit-sym w)))
       (fp-grid-nearest
        raid-enemy-grid wx wy 9.5 ; physics: standard mineral line raid radius
        #:include-bldgs? #f
        #:pred
        (lambda (ee)
          (define e (fp-entry-unit ee))
          (define sym (canon-unit-sym e))
          (and (not (fp-entry-air? ee))
               (univ-hostile-raider? e sym)
               (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE sym)
               (sc2-unit-can-attack-ground? sym)
               (let* ([stats (sc2-unit-combat-stats sym)]
                      [reach (hash-ref stats 'ground-range 0.0)])
                 (and (> (hash-ref stats 'ground-dps 0.0) 0.0)
                      (let ([d (dist2d wx wy (fp-entry-x ee) (fp-entry-y ee))])
                        (if (> reach 1.0) ; physics: ranged fire
                            (let ([radius (+ reach wr (unit-collision-radius sym))])
                              (or (<= d radius)
                                  (and project? (closing-within? e wx wy radius))))
                            (and (not single-line?) (melee-raider? sym)
                                 (<= d melee-contact-radius))))))))))

     ;; Count shots that can land before the next move retry. A single
     ;; aircraft can kill a light worker in two shots even when its average
     ;; damage against an untyped target looks harmless.
     (define (shots-before-retry e sym stats)
       (define spec (sc2-ground-weapon sym))
       (define remaining
         (- worker-retry-sec (max 0.0 (safe-fl (hash-ref e 'weapon-cooldown 0.0) 0.0))
            (hash-ref stats 'damage-point 0.0)))
       (cond
         [(or (negative? remaining) (not spec) (not (positive? (sc2-weapon-spec-period spec)))
              (and (eq? sym 'oracle) (zero? (safe-fl (hash-ref e 'energy #f) 1.0)))) 0]
         [else (add1 (inexact->exact (floor (/ remaining (sc2-weapon-spec-period spec)))))]))

     ;; A single shooter slower than a miner can be handled by the local
     ;; rotation if it cannot kill a healthy worker over two retries.
     ;; Assume its first shot is ready even when it just fired.
     (define (can-rotate-past? e miners)
       (define sym (canon-unit-sym e))
       (define stats (hash-ref SC2-UNIT-COMBAT-STATS-TABLE sym #f))
       (define weapon (and stats (sc2-ground-weapon sym)))
       (and (pair? miners) weapon
            (positive? (sc2-weapon-spec-period weapon))
            (not (sc2-unit-is-flying-sym? sym))
            (not (long-range-raid-sym? sym))
            (not (hash-ref stats 'can-cloak?))
            (zero? (hash-ref stats 'splash-radius))
            (> (hash-ref stats 'ground-range) 1.0) ; physics: ranged fire
            (let* ([w (car miners)]
                   [speed (hash-ref (sc2-unit-combat-stats (canon-unit-sym w)) 'speed)]
                   [shots (add1 (floor (/ group-retry-sec (sc2-weapon-spec-period weapon))))])
              (and (< 0.0 (raider-speed e sym stats) speed)
                   (< 0.0 (* shots (worker-volley-damage e sym w)) (rec-max-hp-sh w))))))

     ;; Closest approach before the next worker order, using only
     ;; displacement measured between two visible observations.
     (define (closing-within? e tx ty reach)
       (define motion (hash-ref (frame-perception-enemy-motion step-fp) (hash-ref e 'id 0) #f))
       (define horizon (SC2-SECONDS->FRAMES worker-retry-sec))
       (and motion (<= 1 (fp-motion-loops motion) horizon)
            (let* ([dx (fp-motion-dx motion)] [dy (fp-motion-dy motion)]
                   [x (- tx (hash-ref e 'x))] [y (- ty (hash-ref e 'y))]
                   [dot (+ (* x dx) (* y dy))])
              (and (positive? dot)
                   (let ([t (min (/ horizon (fp-motion-loops motion))
                                 (/ dot (+ (sqr dx) (sqr dy))))])
                     (<= (+ (sqr (- x (* t dx))) (sqr (- y (* t dy)))) (sqr reach)))))))

     ;; With every other mining base threatened, flight can idle all lines
     ;; at once. While the hall is taking fire, bounced shots can also
     ;; graze miners. Rotate them individually while all can survive the
     ;; next group response interval, assuming the weapon is ready.
     (define (can-wait-for-air-contact? e miners)
       (define sym (canon-unit-sym e))
       (define stats (hash-ref SC2-UNIT-COMBAT-STATS-TABLE sym #f))
       (define spec (and stats (sc2-ground-weapon sym)))
       (define (closing? w)
         (closing-within? e (hash-ref w 'x) (hash-ref w 'y)
                          (+ (hash-ref stats 'ground-range) (unit-collision-radius sym)
                             (unit-collision-radius (canon-unit-sym w)))))
       (and (pair? miners) spec (sc2-unit-is-flying-sym? sym)
            (not (long-range-air-raid-sym? sym))
            (positive? (sc2-weapon-spec-period spec))
            (let ([shots (add1 (floor (/ group-retry-sec (sc2-weapon-spec-period spec))))]
                  [target (hash-ref e 'engaged-target-tag #f)])
              (for/and ([w (in-list miners)])
                (and (not (eqv? target (hash-ref w 'id))) (not (closing? w))
                     (< 0.0 (* shots (worker-volley-damage e sym w)) (rec-total-hp-sh w)))))))

     ;; A bounce can damage a healthy miner without putting it in
     ;; immediate danger. Assume a ready volley and allow time for a
     ;; group response followed by one individual retry.
     (define (air-return-safe? e)
       (define sym (canon-unit-sym e))
       (define spec (sc2-ground-weapon sym))
       (define period (and spec (sc2-weapon-spec-period spec)))
       (define shots
         (and period (positive? period)
              (add1 (floor (/ (+ group-retry-sec worker-retry-sec) period)))))
       (define target (hash-ref e 'engaged-target-tag #f))
       (lambda (w)
         (and shots (not (eqv? target (hash-ref w 'id)))
              (< 0 (* shots (worker-volley-damage e sym w)) (rec-total-hp-sh w)))))

     (define (damage-before-retry e sym stats w)
       (define shots (shots-before-retry e sym stats))
       (cond
         [(zero? shots) 0.0]
         ;; A single-target weapon cannot focus every full-health miner.
         ;; Keep healthy miners under a tower firing on the raider.
         ;; Injured miners, siege attacks and splash still trigger escape.
         [(and (raid-air-sym? sym) (not (long-range-air-raid-sym? sym))
               (zero? (hash-ref stats 'splash-radius))
               (>= (rec-total-hp-sh w) (rec-max-hp-sh w))
               (not (unanswered-aircraft? step-fp e (hash-ref e 'x) (hash-ref e 'y)
                                          (unit-collision-radius sym)
                                          #:cover-worker w
                                          #:detected-at? point-covered-by-ally-detection?)))
          0.0]
         [else (* shots (worker-volley-damage e sym w))]))

     ;; In 53c79d54 the next Probe often died before a wounded worker
     ;; could leave. Require losses on separate observations in the same
     ;; firing area and no answer from mobile or static anti-air. The
     ;; existing casualty history expires after two move retries.
     (define (sustained-air-raid? e miners)
       (define sym (canon-unit-sym e))
       (define stats (sc2-unit-combat-stats sym))
       (define x (hash-ref e 'x))
       (define y (hash-ref e 'y))
       (define reach (+ (hash-ref stats 'ground-range) (unit-collision-radius sym)
                        (unit-collision-radius (canon-unit-sym (car miners))))) ; physics: worker contact radius
       (define first-loss #f)
       (and (eqv? (hash-ref e 'display-type 1) 1)
            (not (rec-hallucination? e))
            (or (not (eq? sym 'oracle)) (positive? (safe-fl (hash-ref e 'energy #f) 0.0)))
            (for/or ([v (in-list recent-worker-death-sites)]
                     #:when (<= (dist2d x y (vector-ref v 0) (vector-ref v 1)) reach))
              (define tick (vector-ref v 2))
              (cond [first-loss (not (= first-loss tick))]
                    [else (set! first-loss tick) #f]))
            (unanswered-air-attack? e miners)))

     ;; A safe miner may already be walking back into the firing area.
     ;; Match the observed Gather order to a live patch at this base.
     (define (include-exposed-gatherers miners at-risk aircraft patches)
       (define targets
         (for/hasheqv ([mp (in-list patches)]
                       #:when (and (exact-positive-integer? (hash-ref mp 'id #f))
                                   (positive? (safe-int (or (hash-ref mp 'mineral-contents #f)
                                                            (hash-ref mp 'minerals 0))))))
           (values (hash-ref mp 'id) mp)))
       (define threatened (list->seteq at-risk))
       (define (inbound? w)
         (define mp (hash-ref targets (hash-ref w 'order-target-id #f) #f))
         (and mp
              (eq? (sc2-canonical-order-ability (hash-ref w 'order-ability-id 0)) 'harvest-gather)
              (worker-route-exposed? step-fp (hash-ref w 'x) (hash-ref w 'y)
                                     (hash-ref mp 'x) (hash-ref mp 'y)
                                     #:threat? (lambda (entry) (eq? (fp-entry-unit entry) aircraft)))))
       (filter (lambda (w) (or (set-member? threatened w) (inbound? w))) miners))

     ;; A shared destination can send workers on the far side straight
     ;; through the attacker. Each group moves away on its dominant axis.
     (define (escape-side e w)
       (define dx (- (hash-ref w 'x) (hash-ref e 'x)))
       (define dy (- (hash-ref w 'y) (hash-ref e 'y)))
       (if (> (abs dx) (abs dy))
           (if (positive? dx) 'east 'west)
           (if (positive? dy) 'north 'south)))

     ;; When every miner is on the same side, a single exit lets the
     ;; aircraft follow the entire line. Separate the two flanks along
     ;; the ray from the attacker through the group, without crossing it.
     (define (air-exit-groups e ws)
       (define sides (group-by (lambda (w) (escape-side e w)) ws))
       (cond
         [(or (null? (cdr ws)) (pair? (cdr sides))) (values sides #f)]
         [else
          (define-values (x y) (worker-group-origin home-grid ws))
          (define dx (- x (hash-ref e 'x)))
          (define dy (- y (hash-ref e 'y)))
          (define-values (left right)
            (partition (lambda (w)
                         (> (* dx (- (hash-ref w 'y) y)) (* dy (- (hash-ref w 'x) x))))
                       ws))
          (if (and (pair? left) (pair? right))
              (values (list left right) #t)
              (values sides #f))]))

     ;; A single-target aircraft cannot apply its entire volley to
     ;; every miner in reach. Preserve injured miners and prefer a live
     ;; target. Without a target, cover the closest possible victims,
     ;; at most one healthy miner per shot before the next move.
     (define (focus-air-rotation tid site e candidates)
       (define sym (canon-unit-sym e))
       (define target (hash-ref e 'engaged-target-tag #f))
       (define attacker (hash-ref e 'id 0))
       (define prev (hash-ref raid-evac-l2s 'air-rotation #f))
       (define (remember miners)
         (hash-set! raid-evac-l2s 'air-rotation
                    (air-rotation site tid attacker (for/seteqv ([w (in-list miners)]) (hash-ref w 'id))))
         miners)
       (define-values (priority healthy)
         (partition (lambda (w)
                      (or (eqv? target (hash-ref w 'id))
                          (< (rec-total-hp-sh w) (rec-max-hp-sh w))))
                    candidates))
       (cond
         [(null? candidates) '()]
         [(pair? priority) (remember priority)]
         ;; The previous move changes who is closest. Do not cycle
         ;; through every healthy miner on the evidence of one death.
         [(and prev (eq? site (air-rotation-site prev))
               (eqv? tid (air-rotation-base prev)) (eqv? attacker (air-rotation-raider prev)))
          (filter (lambda (w) (set-member? (air-rotation-tags prev) (hash-ref w 'id))) healthy)]
         [else
          (define shots (shots-before-retry e sym (sc2-unit-combat-stats sym)))
          (define (distance w)
            (dist2d (hash-ref w 'x) (hash-ref w 'y) (hash-ref e 'x) (hash-ref e 'y)))
          (remember (take (sort healthy < #:key distance #:cache-keys? #t) (min shots (length healthy))))]))

     ;; Attribute each focused volley to just one miner. When the
     ;; target is hidden, a closer defender can draw the blow instead.
     (define likely-targets (make-hasheq))
     (define (likely-target e reach)
       (hash-ref! likely-targets e
                  (lambda ()
                    (define tag (hash-ref e 'engaged-target-tag 0))
                    (cond
                      [(exact-positive-integer? tag) tag]
                      [else
                       (define near
                         (fp-grid-nearest (frame-perception-ally-ground-grid step-fp)
                                          (hash-ref e 'x) (hash-ref e 'y) reach
                                          #:include-bldgs? #f))
                       (and near (fp-entry-tag near))]))))

     ;; After a nearby death, step out before the next lethal volley.
     (define (under-lethal-fire? w)
       (define wr (unit-collision-radius (canon-unit-sym w)))
       (define hp (rec-total-hp-sh w))
       (define damage 0.0)
       (define shooters 0)
       (fp-grid-ormap-within
        raid-enemy-grid
        (hash-ref w 'x) (hash-ref w 'y)
        9.5 ; physics: mobile raiders within the mineral line
        (lambda (ee d2)
          (define e (fp-entry-unit ee))
          (define sym (canon-unit-sym e))
          (define stats (hash-ref SC2-UNIT-COMBAT-STATS-TABLE sym #f))
          (and stats (univ-hostile-raider? e sym)
               (positive? (hash-ref stats 'speed)) ; exclude siege modes with dead zones
               (or (> (hash-ref stats 'ground-range) 1.0) ; physics: ranged weapon
                   (and (melee-raider? sym) (eqv? (likely-target e melee-contact-radius) (hash-ref w 'id))))
               (positive? (hash-ref stats 'ground-dps))
               (<= d2 (sqr (+ wr (unit-collision-radius sym) (hash-ref stats 'ground-range))))
               ;; A concentrated first volley can kill before sustained
               ;; damage would. Only credit the extra burst at the likely
               ;; target. Other miners still face the sustained threat.
               (let* ([shots (damage-before-retry e sym stats w)]
                      [sustained (* worker-retry-sec (hash-ref stats 'ground-dps))]
                      [amount
                       (cond
                         [(or (fp-entry-air? ee) (melee-raider? sym)) shots]
                         [(and (> shots sustained)
                               (eqv? (likely-target e (+ wr (unit-collision-radius sym)
                                                         (hash-ref stats 'ground-range)))
                                     (hash-ref w 'id)))
                          shots]
                         [else sustained])])
                 (when (positive? amount)
                   (set! shooters (add1 shooters))
                   (set! damage (+ damage amount)))
                 (or (and (> shooters 1) (>= damage hp))
                     (and (fp-entry-air? ee) (>= amount hp))))))
        #:include-bldgs? #f))

     (define (exposed-miners miners)
       (for/hasheqv ([w (in-list miners)]
                     #:when (and (recently-hit? w) (< (rec-total-hp-sh w) (rec-max-hp-sh w)))
                     #:do [(define attacker (threat-in-reach w))]
                     #:when attacker)
         (values (hash-ref w 'id) (fp-entry-unit attacker))))

     ;; Evaluate each ready grounded TownHall for mine quarantine, pre-breach wall collapse, & raid evac
     (for ([th (in-list ready-gnd-ths)])
       (define tid (hash-ref th 'id 0))
       (define thx (safe-fl (hash-ref th 'x base-x) base-x))
       (define thy (safe-fl (hash-ref th 'y base-y) base-y))
       (define prev-st (hash-ref raid-evac-state-ht tid #f))
       (define near-mps
         (filter (lambda (mp)
                   (and (hash? mp)
                        (let ([dx (- thx (safe-fl (hash-ref mp 'x 9999.0) 9999.0))])
                          (and (<= (abs dx) 12.0)
                               (let ([dy (- thy (safe-fl (hash-ref mp 'y 9999.0) 9999.0))])
                                 (and (<= (abs dy) 12.0)
                                      (<= (+ (* dx dx) (* dy dy)) 144.0))))))) ; physics: <=12.0t owned mineral line
                 step-mps))
       (when (and legal-mineral? (pair? near-mps))
         (hash-set! patches-by-hall (cons thx thy) near-mps))
       (define-values (mcx mcy)
         (if (pair? near-mps)
             (let ([nm (exact->inexact (length near-mps))])
               (values (/ (for/sum ([mp (in-list near-mps)]) (safe-fl (hash-ref mp 'x thx) thx)) nm)
                       (/ (for/sum ([mp (in-list near-mps)]) (safe-fl (hash-ref mp 'y thy) thy)) nm)))
             (values thx thy)))

       ;; Collect local enemies within 29.0t
       (define local-e-units '())
       (define local-e-seen-tags (mutable-seteqv))
       (fp-grid-for-each-within
        raid-enemy-grid thx thy 29.0 ; physics: 12.0t mineral offset + 17.0t long-range exit band
        (lambda (ee _d2)
          (define e (fp-entry-unit ee))
          (when (hash? e)
            (define etag (hash-ref e 'id 0))
            (when (> etag 0) (set-add! local-e-seen-tags etag))
            (set! local-e-units (cons e local-e-units))))
        #:include-bldgs? #f)
       (for ([sh (in-list enemy-adept-shades)])
         (define stag (hash-ref sh 'id 0))
         (when (and (<= (dist2d (safe-fl (hash-ref sh 'x 9999.0) 9999.0)
                                (safe-fl (hash-ref sh 'y 9999.0) 9999.0)
                                thx thy)
                        25.0)
                    (not (and (> stag 0) (set-member? local-e-seen-tags stag))))
           (when (> stag 0) (set-add! local-e-seen-tags stag))
           (set! local-e-units (cons sh local-e-units))))
       (for ([at (in-list enemy-auto-turrets-midlate)])
         (define atag (hash-ref at 'id 0))
         (when (and (<= (dist2d (safe-fl (hash-ref at 'x 9999.0) 9999.0)
                                (safe-fl (hash-ref at 'y 9999.0) 9999.0)
                                thx thy)
                        25.0)
                    (not (and (> atag 0) (set-member? local-e-seen-tags atag))))
           (when (> atag 0) (set-add! local-e-seen-tags atag))
           (set! local-e-units (cons at local-e-units))))

       ;; Update Burrowed Widow Mine / Stealth-Mine Quarantine (`v2-mine-quarantine-ht`, #5193731):
       ;; 1. Track enemy drop-ship presence within 13.0t of this base
       (for ([e (in-list local-e-units)])
         (define es (canon-unit-sym e))
         (when (and (not (rec-hallucination? e))
                    (dropship-raid-sym? es)
                    (<= (min (dist2d (safe-fl (hash-ref e 'x 9999.0) 9999.0)
                                     (safe-fl (hash-ref e 'y 9999.0) 9999.0) mcx mcy)
                             (dist2d (safe-fl (hash-ref e 'x 9999.0) 9999.0)
                                     (safe-fl (hash-ref e 'y 9999.0) 9999.0) thx thy))
                        13.0)) ; physics: <=13.0t drop-ship unload proximity
           (hash-set! dropship-near-th-ht tid frame)))
       (define recent-dropship-96f?
         (<= (- frame (hash-ref dropship-near-th-ht tid -9999))
             (SC2-SECONDS->FRAMES 4.3))) ; physics: <=96f (~4.3s) post-drop mine burrow window

       ;; 2. Visible Widow Mines or hidden shimmers near mineral line
       (define visible-local-mines
         (filter (lambda (e)
                   (and (not (rec-hallucination? e))
                        (widow-mine-sym? (canon-unit-sym e))
                        (<= (min (dist2d (safe-fl (hash-ref e 'x 9999.0) 9999.0)
                                         (safe-fl (hash-ref e 'y 9999.0) 9999.0) mcx mcy)
                                 (dist2d (safe-fl (hash-ref e 'x 9999.0) 9999.0)
                                         (safe-fl (hash-ref e 'y 9999.0) 9999.0) thx thy))
                            14.5))) ; physics: <=14.5t Widow Mine sighting near mineral line
                 local-e-units))
       (define local-hidden-shimmers
         (filter (lambda (ce)
                   (define eu (if (hash? ce) ce (fp-entry-unit ce)))
                   (define ex (if (hash? ce) (safe-fl (hash-ref ce 'x 9999.0) 9999.0) (fp-entry-x ce)))
                   (define ey (if (hash? ce) (safe-fl (hash-ref ce 'y 9999.0) 9999.0) (fp-entry-y ce)))
                   (define es (if (hash? eu) (canon-unit-sym eu) 'unknown))
                   (and (<= (min (dist2d ex ey mcx mcy) (dist2d ex ey thx thy)) 13.5) ; physics: <=13.5t hidden shimmer at mineral line
                        (or (widow-mine-sym? es)
                            (memq es '(lurker lurker-mp lurker-burrowed lurker-mp-burrowed dark-templar))
                            (and (memq enemy-race '(Terran Random Unknown))
                                 (or recent-dropship-96f?
                                     (= (safe-int (and (hash? eu) (hash-ref eu 'display-type 1)) 1) 2)))))) ; sc2-constant: DisplayType.Hidden = 2
                 cloaked-or-burrowed-enemies))
       ;; 3. Multi-worker simultaneous splash death (>=2 deaths within <=4f and <=4.0t near mineral line after drop/Terran)
       (define local-splash-death-xy
         (and (memq enemy-race '(Terran Random Unknown))
              recent-dropship-96f?
              (let ([local-ds
                     (filter (lambda (dv)
                               (and (<= (- frame (vector-ref dv 2)) 8) ; physics: <=8f fresh multi-kill burst
                                    (<= (min (dist2d (vector-ref dv 0) (vector-ref dv 1) mcx mcy)
                                             (dist2d (vector-ref dv 0) (vector-ref dv 1) thx thy))
                                        12.5)))
                             recent-worker-death-sites)])
                (and (>= (length local-ds) 2) ; physics: >=2 workers killed simultaneously = Sentinel Missile splash
                     (let ([d0 (car local-ds)])
                       (cons (vector-ref d0 0) (vector-ref d0 1)))))))

       ;; Prune cleared quarantine entries & merge newly observed mine sites
       (define prev-q-list (hash-ref mine-quarantine-ht tid '()))
       (define kept-q-list
         (filter
          (lambda (qv)
            ;; qv = #(mx my seen-frame mine-tag clear-since-or-#f)
            (define qx (vector-ref qv 0))
            (define qy (vector-ref qv 1))
            (define qseen (vector-ref qv 2))
            (define qtag (vector-ref qv 3))
            (define qclr (vector-ref qv 4))
            (cond
              [(and (> qtag 0) (set-member? dead-tags-top qtag)) #f] ; physics: confirmed mine tag killed
              [(> (- frame qseen) (SC2-SECONDS->FRAMES 150.0)) #f] ; governor-param: 150s stale mine quarantine TTL
              [else
               (define still-present?
                 (or (ormap (lambda (m)
                              (or (and (> qtag 0) (= (hash-ref m 'id -1) qtag))
                                  (<= (dist2d qx qy
                                              (safe-fl (hash-ref m 'x 9999.0) 9999.0)
                                              (safe-fl (hash-ref m 'y 9999.0) 9999.0))
                                      6.5))) ; physics: <=6.5t visible mine still present
                            visible-local-mines)
                     (ormap (lambda (ce)
                              (define ex (if (hash? ce) (safe-fl (hash-ref ce 'x 9999.0) 9999.0) (fp-entry-x ce)))
                              (define ey (if (hash? ce) (safe-fl (hash-ref ce 'y 9999.0) 9999.0) (fp-entry-y ce)))
                              (<= (dist2d qx qy ex ey) 6.5)) ; physics: <=6.5t hidden shimmer still present
                            local-hidden-shimmers)))
               (cond
                 [still-present? #t]
                 [(point-covered-by-ally-detection? qx qy)
                  ;; Detection covers (qx, qy) and 0 mines/shimmers exist within 6.5t -> clear after 24f!
                  (and (exact-integer? qclr) (< (- frame qclr) (SC2-SECONDS->FRAMES 1.07)))] ; governor-param: 24f (~1.07s) verified detector sweep
                 [else #t])]))
          (map (lambda (qv)
                 (define qx (vector-ref qv 0))
                 (define qy (vector-ref qv 1))
                 (define qseen (vector-ref qv 2))
                 (define qtag (vector-ref qv 3))
                 (define qclr (vector-ref qv 4))
                 (define present-now?
                   (or (ormap (lambda (m)
                                (or (and (> qtag 0) (= (hash-ref m 'id -1) qtag))
                                    (<= (dist2d qx qy
                                                (safe-fl (hash-ref m 'x 9999.0) 9999.0)
                                                (safe-fl (hash-ref m 'y 9999.0) 9999.0))
                                        6.5)))
                              visible-local-mines)
                       (ormap (lambda (ce)
                                (define ex (if (hash? ce) (safe-fl (hash-ref ce 'x 9999.0) 9999.0) (fp-entry-x ce)))
                                (define ey (if (hash? ce) (safe-fl (hash-ref ce 'y 9999.0) 9999.0) (fp-entry-y ce)))
                                (<= (dist2d qx qy ex ey) 6.5))
                              local-hidden-shimmers)))
                 (cond
                   [present-now? (vector qx qy frame qtag #f)]
                   [(point-covered-by-ally-detection? qx qy)
                    (vector qx qy qseen qtag (or qclr frame))]
                   [else (vector qx qy qseen qtag #f)]))
               prev-q-list)))
       (define next-q-list
         (let* ([q1
                 (for/fold ([acc kept-q-list]) ([m (in-list visible-local-mines)])
                   (define mx0 (safe-fl (hash-ref m 'x mcx) mcx))
                   (define my0 (safe-fl (hash-ref m 'y mcy) mcy))
                   (define mtag (safe-int (hash-ref m 'id 0) 0))
                   (if (ormap (lambda (qv)
                                (or (and (> mtag 0) (= (vector-ref qv 3) mtag))
                                    (<= (dist2d mx0 my0 (vector-ref qv 0) (vector-ref qv 1)) 3.5)))
                              acc)
                       (map (lambda (qv)
                              (if (or (and (> mtag 0) (= (vector-ref qv 3) mtag))
                                      (<= (dist2d mx0 my0 (vector-ref qv 0) (vector-ref qv 1)) 3.5))
                                  (vector mx0 my0 frame (if (> mtag 0) mtag (vector-ref qv 3)) #f)
                                  qv))
                            acc)
                       (cons (vector mx0 my0 frame mtag #f) acc)))]
                [q2
                 (for/fold ([acc q1]) ([ce (in-list local-hidden-shimmers)])
                   (define sx0 (if (hash? ce) (safe-fl (hash-ref ce 'x mcx) mcx) (fp-entry-x ce)))
                   (define sy0 (if (hash? ce) (safe-fl (hash-ref ce 'y mcy) mcy) (fp-entry-y ce)))
                   (define stag (if (hash? ce) (safe-int (hash-ref ce 'id 0) 0) (fp-entry-tag ce)))
                   (if (ormap (lambda (qv) (<= (dist2d sx0 sy0 (vector-ref qv 0) (vector-ref qv 1)) 4.0)) acc)
                       acc
                       (cons (vector sx0 sy0 frame stag #f) acc)))]
                [q3
                 (if (and local-splash-death-xy
                          (not (ormap (lambda (qv)
                                        (<= (dist2d (car local-splash-death-xy) (cdr local-splash-death-xy)
                                                    (vector-ref qv 0) (vector-ref qv 1))
                                            5.0))
                                      q2)))
                     (cons (vector (car local-splash-death-xy) (cdr local-splash-death-xy) frame 0 #f) q2)
                     q2)])
           q3))
       (if (pair? next-q-list)
           (begin
             (hash-set! mine-quarantine-ht tid next-q-list)
             (set! quarantined-th-tags (cons tid quarantined-th-tags))
             (for ([qv (in-list next-q-list)])
               (set! quarantine-pts (cons (cons (vector-ref qv 0) (vector-ref qv 1)) quarantine-pts))))
           (hash-remove! mine-quarantine-ht tid))
       (define base-mine-quarantined? (pair? next-q-list))

       ;; Local mineral-line workers at this TownHall
       (define local-ws
         (filter (lambda (w)
                   (define wid (hash-ref w 'id 0))
                   (and (> wid 0)
                        (not (set-member? claimed-builders wid))
                        (not (set-member? leased-def-set wid))
                        (not (set-member? proxy-wset-all wid))
                        (not (hash-has-key? ret-wht wid))
                        (not (and active-scout-wid-now (= wid active-scout-wid-now)))
                        (not (and pending-scout-wid (= wid pending-scout-wid)))
                        (let ([wx (safe-fl (hash-ref w 'x 9999.0) 9999.0)]
                              [wy (safe-fl (hash-ref w 'y 9999.0) 9999.0)])
                          (or (<= (dist2d wx wy thx thy) 11.5) ; physics: <=11.5t TH mineral workers
                              (<= (dist2d wx wy mcx mcy) 11.5))))) ; physics: <=11.5t mineral-line workers
                 workers))

       ;; At the main, count only attackers that can already hit the
       ;; failing wall. Outer bases retain the wider approach warning.
       (define outer-base? (> (dist2d thx thy base-x base-y) 16.0)) ; physics: main perimeter
       (define critical-wall-bldg
         (and (not single-line?)
              (findf (lambda (ab)
                       (and (hash? ab)
                            (let ([bid (hash-ref ab 'id 0)]
                                  [bsym (canon-struct-sym ab)])
                              (and (> bid 0)
                                   (memq bsym '(pylon gateway warp-gate forge cybernetics-core shield-battery photon-cannon
                                                supply-depot supply-depot-lowered barracks bunker
                                                evolution-chamber roach-warren spine-crawler))
                                   (<= (- frame (hash-ref ally-dmg-frame-ht bid -9999))
                                       (SC2-SECONDS->FRAMES 2.14)) ; physics: <=48f active enemy fire on wall structure
                                   (<= (dist2d thx thy
                                               (safe-fl (hash-ref ab 'x 9999.0) 9999.0)
                                               (safe-fl (hash-ref ab 'y 9999.0) 9999.0))
                                       16.5) ; physics: <=16.5t front wall of outer base
                                   (< (/ (rec-total-hp-sh ab 400.0)
                                         (max 1.0 (* (rec-max-hp-sh ab 400.0)
                                                     (+ 0.10 (* 0.90 (safe-fl (hash-ref ab 'build-progress 1.0) 1.0))))))
                                      0.45))))) ; pro-data: <45% remaining wall integrity triggers pre-breach check
                     non-tumor-ally-bldgs)))

       ;; A worker can finish its move while the origin is still under attack.
       ;; Evaluate the destination even if its enemy grid is empty.
       (define (arrived? w)
         (define ability (safe-int (hash-ref w 'order-ability-id 0)))
         (define wx (hash-ref w 'x))
         (define wy (hash-ref w 'y))
         (define (close? x y)
           (<= (dist2d wx wy x y) 4.0)) ; physics: evacuation arrival radius
         (define (live-patch? mp)
           (positive? (safe-int (or (hash-ref mp 'mineral-contents #f)
                                    (hash-ref mp 'minerals 0)))))
         (define (beside-live-patch? mp)
           (and (close? (hash-ref mp 'x) (hash-ref mp 'y)) (live-patch? mp)))
         (define prior (hash-ref raid-evac-worker-ht (hash-ref w 'id) #f))
         ;; A large formation can finish behind the hall, far from every
         ;; patch. Widen the handoff only at the admitted MOVE destination.
         (define (settled-at-destination?)
           (and (not (= tid (vector-ref prior 0)))
                (<= 0 (vector-ref prior 1) frame)
                (evac-target? thx thy prior)
                (negative? (+ (* (- wx thx) (- mcx thx)) (* (- wy thy) (- mcy thy))))
                (<= (dist2d wx wy thx thy) SC2-BASE-RESOURCE-RADIUS)
                (ormap live-patch? near-mps)))
         ;; A crowd can settle beside an outer patch without ever entering
         ;; the center of the line. Ignore depleted patches and active moves.
         (and prior
              (cond
                [(zero? ability)
                 (or (close? thx thy) (close? mcx mcy)
                     (ormap beside-live-patch? near-mps) (settled-at-destination?))]
                [(memv ability '(166 295 298 1183 3666))
                 (for/or ([mp (in-list near-mps)])
                   (and (eqv? (hash-ref w 'order-target-id #f) (hash-ref mp 'id 0))
                        (or (close? thx thy) (close? mcx mcy) (beside-live-patch? mp))))]
                [else #f])))
       (define arrivals
         (if (or prev-st (null? near-mps) (hash-empty? raid-evac-worker-ht)
                 (not (completed-hall? th)))
             '()
             (for/list ([w (in-list local-ws)] #:when (arrived? w))
               (hash-ref w 'id))))
       (when (or prev-st (pair? arrivals) (pair? local-e-units) base-mine-quarantined? critical-wall-bldg (pair? hostile-effect-circles))
         (define nuke-near-th?
           (and (pair? active-nuke-pts)
                (ormap (lambda (np) (<= (dist2d thx thy (car np) (cdr np)) 13.0)) active-nuke-pts)))
         (define local-worker-dmg-48f? (ormap recently-hit? local-ws))
         ;; A pack outside the wall should not interrupt mining. Before the general
         ;; raid window, require a real melee unit beside a recently hit miner.
         (define melee-breach?
           (and (not midlate-univ-evac-window?)
                local-worker-dmg-48f?
                (for/or ([w (in-list local-ws)] #:when (recently-hit? w))
                  (fp-grid-ormap-within
                   raid-enemy-grid (hash-ref w 'x) (hash-ref w 'y)
                   melee-contact-radius
                   (lambda (ee _d2)
                     (define e (fp-entry-unit ee))
                     (define sym (canon-unit-sym e))
                     (and (melee-raider? sym) (univ-hostile-raider? e sym)))
                   #:include-bldgs? #f))))
         (define local-loss
           (for/first ([v (in-list recent-worker-death-sites)]
                       #:when (or (<= (dist2d (vector-ref v 0) (vector-ref v 1) mcx mcy) 14.5)
                                  (<= (dist2d (vector-ref v 0) (vector-ref v 1) thx thy) 14.5)))
             v))
         (define local-worker-died-48f? (and local-loss #t))

         (define-values (raiders-9.5 entering-raiders hostile-raiders-16 raiders-13.0 dropships-10.5 wall-attackers)
           (for/fold ([r9 '()] [entering '()] [h16 '()] [r13 '()] [ds10 '()] [wb18 '()]) ([e (in-list local-e-units)])
             (cond
               [(rec-hallucination? e)
                (values r9 entering h16 r13 ds10 wb18)]
               [else
                (define esym
                  (if (adept-shade-rec? e)
                      'adept-phase-shift
                      (canon-unit-sym e)))
                (define ex (safe-fl (hash-ref e 'x 9999.0) 9999.0))
                (define ey (safe-fl (hash-ref e 'y 9999.0) 9999.0))
                (define d (min (dist2d ex ey mcx mcy) (dist2d ex ey thx thy)))
                (define is-dropship?
                  (and dropship-prepull-window? (dropship-raid-sym? esym)))
                (define is-mine? (widow-mine-sym? esym))
                (define is-adept-or-shade?
                  (and adept-shade-window? (memq esym '(adept adept-phase-shift))))
                (define is-lr-raider?
                  (and early-mid-lr-evac-window? (long-range-raid-sym? esym)))
                (define narrow-match?
                  (or (raid-air-sym? esym)
                      is-dropship?
                      is-mine?
                      is-lr-raider?
                      (and allow-gnd-raid-evac?
                           (raid-gnd-sym? esym)
                           (or (not (eq? esym 'adept-phase-shift)) adept-shade-window?))))
                (define univ-match?
                  (and (or midlate-univ-evac-window?
                           (and melee-breach? (melee-raider? esym)))
                       (univ-hostile-raider? e esym)))
                (define hostile-16t-match?
                  (and (univ-hostile-raider? e esym)
                       (or allow-gnd-raid-evac?
                           is-mine?
                           (raid-air-sym? esym)
                           (eq? (hash-ref e 'flying? #f) #t)
                           (sc2-unit-is-flying-sym? esym))))
                (define enter-r
                  (cond
                    [is-lr-raider? 14.5] ; pro-data: <=14.5t long-range siege/capital enter trigger
                    [is-adept-or-shade? 12.0] ; pro-data: <=12.0t early Adept/Shade trigger
                    [(or is-dropship? is-mine?) 10.5] ; pro-data: <=10.5t Medivac/WarpPrism drop & Widow Mine pre-pull (#5193731)
                    [else 9.5])) ; physics: <=9.5t standard raider trigger
                (define exit-r
                  (cond
                    [is-lr-raider? 17.0] ; pro-data: >17.0t long-range clear hysteresis
                    [is-adept-or-shade? 14.0] ; physics: >14.0t Adept/Shade exit hysteresis
                    [(or is-dropship? is-mine?) 13.5] ; physics: >13.5t drop-ship / Widow Mine exit hysteresis
                    [else 13.0])) ; physics: >13.0t standard exit hysteresis
                (define add-r9? (and narrow-match? (<= d enter-r)))
                ;; A wave already inside the outer perimeter can close
                ;; the exit before the workers get another move.
                (define entering?
                  (and univ-match?
                       (if is-lr-raider? (<= d 14.5)
                           (or (< d 10.0)
                               (and (<= d 13.0) (not (hash-ref e 'flying? #f))
                                    (not (sc2-unit-is-flying-sym? esym))
                                    (not is-mine?)
                                    (or (closing-within? e thx thy 10.0)
                                        (closing-within? e mcx mcy 10.0)))))))
                (define add-h16? (and hostile-16t-match? (<= d 16.0)))
                (define add-ds10? (and is-dropship? (<= d 10.5)))
                (define attacking-wall?
                  (and critical-wall-bldg
                       (or outer-base? (sc2-unit-can-attack-ground? esym))
                       (univ-hostile-raider? e esym)
                       (<= (dist2d ex ey
                                   (safe-fl (hash-ref critical-wall-bldg 'x thx) thx)
                                   (safe-fl (hash-ref critical-wall-bldg 'y thy) thy))
                           (if outer-base?
                               18.5 ; physics: outer wall pressure radius
                               (+ (hash-ref (sc2-unit-combat-stats esym) 'ground-range)
                                  (unit-collision-radius esym)
                                  (unit-collision-radius (canon-struct-sym critical-wall-bldg)))))))
                (define add-r13?
                  (or (and narrow-match? (<= d exit-r))
                      (and univ-match? (<= d (if is-lr-raider? 17.0 13.0)))
                      (and local-worker-died-48f? add-h16?)
                      attacking-wall?))
                (values (if add-r9? (cons e r9) r9)
                        (if entering? (cons e entering) entering)
                        (if add-h16? (cons e h16) h16)
                        (if add-r13? (cons e r13) r13)
                        (if add-ds10? (cons e ds10) ds10)
                        (if attacking-wall? (cons e wb18) wb18))])))

         (define synthetic-quarantine-raiders
           (if base-mine-quarantined?
               (for/list ([qv (in-list next-q-list)])
                 (hasheq 'type 'widow-mine-burrowed 'x (vector-ref qv 0) 'y (vector-ref qv 1)))
               '()))
         (define raiders-enter-now
           (cond
             [(pair? raiders-9.5) raiders-9.5]
             [(pair? entering-raiders) entering-raiders]
             [(and local-worker-died-48f? (pair? hostile-raiders-16)) hostile-raiders-16]
             [(pair? wall-attackers) wall-attackers]
             [(pair? synthetic-quarantine-raiders) synthetic-quarantine-raiders]
             [else '()]))
         (hash-set! base-meta-ht tid
                    (vector thx thy mcx mcy local-ws raiders-enter-now
                            (append synthetic-quarantine-raiders raiders-13.0)
                            local-loss near-mps))

         ;; A lost sighting is not a kill. Remember every unresolved attacker
         ;; for this raid, including units on the outer edge of the line.
         ;; Unknown tags and mine warnings keep the ordinary clear interval.
         (define (pending-raiders)
           (define prior (and prev-st (> (vector-length prev-st) 4) (vector-ref prev-st 4)))
           (and (not base-mine-quarantined?)
                (or (not prev-st) prior)
                (for/fold ([pending (if prior (set-subtract prior dead-tags-top) (seteqv))])
                          ([e (in-list (append raiders-13.0 hostile-raiders-16))]
                           #:break (not pending))
                  (define tag (hash-ref e 'id #f))
                  (and (exact-positive-integer? tag) (set-add pending tag)))))

         (define lone-raider
           (and (not single-line?) (not local-worker-died-48f?)
                (not base-mine-quarantined?) (not critical-wall-bldg)
                (null? dropships-10.5)
                (pair? hostile-raiders-16) (null? (cdr hostile-raiders-16))
                (pair? raiders-13.0) (null? (cdr raiders-13.0))
                (eq? (car hostile-raiders-16) (car raiders-13.0))
                (car hostile-raiders-16)))

         (cond
           [nuke-near-th?
            (when prev-st (release-raid-base-workers! tid))]
           ;; Rotate against a lone shooter the workers can evade or a
           ;; defender can cover. Escalate on reinforcement or a casualty.
           [(and lone-raider
                 (or (and (recently-hit? th)
                          ;; Keep the normal first response until the hall
                          ;; takes a hit. Only recall a group when no other
                          ;; unresolved attacker or injured worker needs cover.
                          (or (not prev-st)
                              (and (not local-worker-dmg-48f?)
                                   (let ([pending (pending-raiders)])
                                     (and pending (= (set-count pending) 1)))))
                          (can-wait-for-air-contact? (car hostile-raiders-16) local-ws)
                          (null? (safer-adj-ths-for tid thx thy)))
                     (can-rotate-past? (car hostile-raiders-16) local-ws)
                     (covered-skirmisher? step-fp (car hostile-raiders-16) prev-ret-set)))
            (when prev-st (release-raid-base-workers! tid))
            (set-add! rotate-only tid)]
           [prev-st
            (define pending (pending-raiders))
            ;; Once the initial escape has had a group response interval,
            ;; reassess the surviving miners even if nobody is in range.
            ;; Waiting for a new hit can strand everybody indefinitely.
            (when (and lone-raider pending (= 1 (set-count pending))
                       (>= (- frame (vector-ref prev-st 0)) (SC2-SECONDS->FRAMES group-retry-sec))
                       (null? active-nuke-pts)
                       (sc2-unit-is-flying-sym? (canon-unit-sym lone-raider))
                       (not (long-range-air-raid-sym? (canon-unit-sym lone-raider)))
                       (null? (safer-adj-ths-for tid thx thy)))
              (hash-set! split-evac tid lone-raider))
            (define prev-clr (vector-ref prev-st 1))
            (define clr-since
              (and (not base-mine-quarantined?) (null? raiders-13.0)
                   (if (and (integer? prev-clr) (<= prev-clr frame)) prev-clr frame)))
            (if (and clr-since
                     (or (and pending
                              (or (set-empty? pending)
                                  (and (null? hostile-raiders-16)
                                       (raid-withdrawing? step-fp pending (- frame clr-since)
                                                         thx thy mcx mcy))))
                         (>= (- frame clr-since) (SC2-SECONDS->FRAMES 2.14)))) ; governor-param: wait after losing vision
                (begin
                  (set! cleared-raid-halls (set-add cleared-raid-halls tid))
                  (release-raid-base-workers! tid))
                (hash-set! raid-evac-state-ht tid
                           (vector (vector-ref prev-st 0) clr-since thx thy pending)))]
           [(and (or base-mine-quarantined?
                     (pair? raiders-9.5)
                     (pair? entering-raiders)
                     (pair? dropships-10.5)
                     (pair? wall-attackers)
                     (and local-worker-died-48f? (pair? hostile-raiders-16)))
                 (>= (length local-ws) 2)) ; pro-data: >=2 mineral workers for batched evac cohort
            (define air-rs
              (filter (lambda (e)
                        (define es (canon-unit-sym e))
                        (or (raid-air-sym? es) (long-range-air-raid-sym? es) (dropship-raid-sym? es)))
                      raiders-9.5))
            (define gnd-rs
              (filter (lambda (e)
                        (define es (canon-unit-sym e))
                        (or (adept-shade-rec? e) (raid-gnd-sym? es) (long-range-gnd-raid-sym? es)))
                      raiders-9.5))
            (define (raider-outranges-static? e)
              (define es (canon-unit-sym e))
              (and (long-range-raid-sym? es)
                   (> (min (dist2d (safe-fl (hash-ref e 'x 9999.0) 9999.0)
                                   (safe-fl (hash-ref e 'y 9999.0) 9999.0) mcx mcy)
                           (dist2d (safe-fl (hash-ref e 'x 9999.0) 9999.0)
                                   (safe-fl (hash-ref e 'y 9999.0) 9999.0) thx thy))
                      8.0))) ; physics: >8.0t siege/capital outranges 6..7t static turrets/PF
            (define air-r-val (for/sum ([e (in-list air-rs)]) (raid-unit-val (canon-unit-sym e))))
            (define gnd-r-val
              (for/sum ([e (in-list gnd-rs)])
                (raid-unit-val (if (adept-shade-rec? e) 'adept-phase-shift (canon-unit-sym e)))))
            (define shade-r-val
              (for/sum ([e (in-list gnd-rs)] #:when (adept-shade-rec? e))
                (raid-unit-val 'adept-phase-shift)))
            (define adept-r-val
              (for/sum ([e (in-list gnd-rs)]
                        #:when (or (adept-shade-rec? e) (eq? (canon-unit-sym e) 'adept)))
                (raid-unit-val 'adept)))
            (define has-widow-mine-raider?
              (or base-mine-quarantined?
                  (ormap (lambda (e) (widow-mine-sym? (canon-unit-sym e))) gnd-rs)))
            (define has-stealth-raider?
              (or base-mine-quarantined?
                  (ormap (lambda (e)
                           (memq (canon-unit-sym e)
                                 '(dark-templar widow-mine-burrowed lurker lurker-mp lurker-burrowed lurker-mp-burrowed)))
                         gnd-rs)))
            (define local-aa-def-val 0.0)
            (define local-gnd-def-val 0.0)
            (define local-aa-def-val-14t 0.0)
            (define local-gnd-def-val-14t 0.0)
            (define local-any-def-val-14t 0.0)
            ;; A wave can catch the miners before their next move. Count
            ;; only defenders that can already fire on the leading group.
            (define contact?
              (and (pair? entering-raiders)
                   (ormap (lambda (w) (threat-in-reach w #t)) local-ws)))
            (define-values (front max-hull)
              (for/fold ([tags (hasheqv)] [r 0.0])
                        ([e (in-list entering-raiders)] #:when contact?)
                (values (hash-set tags (hash-ref e 'id 0) #t)
                        (max r (unit-collision-radius (canon-unit-sym e))))))
            (define distant-ground-val 0.0)
            (define (covers-front? sym x y)
              (define stats (sc2-unit-combat-stats sym))
              (define reach (+ (unit-collision-radius sym) (hash-ref stats 'ground-range)))
              (and (positive? (hash-ref stats 'ground-dps))
                   (fp-grid-ormap-within
                    raid-enemy-grid x y (+ reach max-hull)
                    (lambda (entry d2)
                      (and (not (fp-entry-air? entry))
                           (hash-ref front (fp-entry-tag entry) #f)
                           (<= d2 (sqr (+ reach (unit-collision-radius (fp-entry-sym entry)))))))
                    #:include-bldgs? #f)))
            (define local-mobile-aa-def-val-14t 0.0)
            (define local-mobile-gnd-def-val-14t 0.0)
            (define local-mobile-any-def-val-14t 0.0)
            (define local-ranged-mine-def-val 0.0)
            (define local-detector? #f)
            (for ([ab (in-list non-tumor-ally-bldgs)] #:when (hash? ab))
              (when (>= (safe-fl (hash-ref ab 'build-progress 1.0) 1.0) SC2-BUILD-COMPLETE-PROGRESS)
                (define ax (safe-fl (hash-ref ab 'x -9999.0) -9999.0))
                (define ay (safe-fl (hash-ref ab 'y -9999.0) -9999.0))
                (define dab (min (dist2d ax ay mcx mcy) (dist2d ax ay thx thy)))
                (when (<= dab 14.0)
                  (define asym (canon-struct-sym ab))
                  (define in-12t? (<= dab 12.0))
                  (when (memq asym '(missile-turret spore-crawler photon-cannon))
                    (set! local-aa-def-val-14t (+ local-aa-def-val-14t 400.0))
                    (when in-12t?
                      (set! local-aa-def-val (+ local-aa-def-val 400.0))
                      (set! local-detector? #t)))
                  (cond
                    [(eq? asym 'planetary-fortress)
                     (set! local-gnd-def-val-14t (+ local-gnd-def-val-14t 500.0))
                     (set! local-any-def-val-14t (+ local-any-def-val-14t 500.0))
                     (when in-12t?
                       (set! local-gnd-def-val (+ local-gnd-def-val 500.0))
                       (set! local-ranged-mine-def-val (+ local-ranged-mine-def-val 500.0)))]
                    [(memq asym '(bunker photon-cannon))
                     (set! local-gnd-def-val-14t (+ local-gnd-def-val-14t 250.0))
                     (set! local-any-def-val-14t (+ local-any-def-val-14t (if (eq? asym 'photon-cannon) 400.0 250.0)))
                     (when in-12t?
                       (set! local-gnd-def-val (+ local-gnd-def-val 250.0))
                       (set! local-ranged-mine-def-val (+ local-ranged-mine-def-val 250.0)))]
                    [(eq? asym 'spine-crawler)
                     (set! local-gnd-def-val-14t (+ local-gnd-def-val-14t 200.0))
                     (set! local-any-def-val-14t (+ local-any-def-val-14t 200.0))
                     (when in-12t?
                       (set! local-gnd-def-val (+ local-gnd-def-val 200.0))
                       (set! local-ranged-mine-def-val (+ local-ranged-mine-def-val 200.0)))]
                    [(memq asym '(missile-turret spore-crawler))
                     (set! local-any-def-val-14t (+ local-any-def-val-14t 400.0))]))))
            (for ([au (in-list ally-units)] #:when (and (hash? au) (combat-unit-record? au #f)))
              (define ax (safe-fl (hash-ref au 'x -9999.0) -9999.0))
              (define ay (safe-fl (hash-ref au 'y -9999.0) -9999.0))
              (define dau (min (dist2d ax ay mcx mcy) (dist2d ax ay thx thy)))
              (when (<= dau 14.0)
                (define asym (canon-unit-sym au))
                (define autag (hash-ref au 'id 0))
                (define retreating-unit?
                  (and (set? prev-ret-set) (> autag 0) (set-member? prev-ret-set autag)))
                (define aval
                  (* (raid-unit-val asym)
                     (if retreating-unit? 0.25 1.0))) ; pro-data: retreating squad discounts mineral-line cover to 0.25x
                (define in-12t? (<= dau 12.0))
                (set! local-any-def-val-14t (+ local-any-def-val-14t aval))
                (set! local-mobile-any-def-val-14t (+ local-mobile-any-def-val-14t aval))
                (unless (air-only-weapons? asym)
                  (set! local-gnd-def-val-14t (+ local-gnd-def-val-14t aval))
                  (set! local-mobile-gnd-def-val-14t (+ local-mobile-gnd-def-val-14t aval))
                  (when (and contact? (not (covers-front? asym ax ay)))
                    (set! distant-ground-val (+ distant-ground-val aval)))
                  (when in-12t?
                    (set! local-gnd-def-val (+ local-gnd-def-val aval))))
                (when in-12t?
                  (when (ally-ranged-mine-clearer-sym? asym)
                    (set! local-ranged-mine-def-val (+ local-ranged-mine-def-val aval))))
                (when (ally-aa-combat-sym? asym)
                  (set! local-aa-def-val-14t (+ local-aa-def-val-14t aval))
                  (set! local-mobile-aa-def-val-14t (+ local-mobile-aa-def-val-14t aval))
                  (when in-12t?
                    (set! local-aa-def-val (+ local-aa-def-val aval))))
                (when (and in-12t? (memq asym '(raven observer observer-siege-mode overseer overseer-siege-mode)))
                  (set! local-detector? #t))))
            (when (ormap (lambda (sv)
                           (<= (min (dist2d (vector-ref sv 0) (vector-ref sv 1) mcx mcy)
                                    (dist2d (vector-ref sv 0) (vector-ref sv 1) thx thy))
                               12.0))
                         friendly-scan-circles)
              (set! local-detector? #t))
            (define eff-air-def-val
              (if (ormap raider-outranges-static? air-rs)
                  local-mobile-aa-def-val-14t
                  local-aa-def-val))
            (define eff-gnd-def-val
              (if (ormap raider-outranges-static? gnd-rs)
                  local-mobile-gnd-def-val-14t
                  local-gnd-def-val))
            (define air-enter?
              (and (pair? air-rs)
                   (or local-worker-dmg-48f?
                       (> air-r-val eff-air-def-val)
                       (for/or ([e (in-list air-rs)])
                         (unanswered-air-attack? e local-ws)))))
            (define mine-quarantine-enter?
              (and has-widow-mine-raider?
                   (or base-mine-quarantined?
                       (not local-detector?)
                       (< local-ranged-mine-def-val 350.0)))) ; physics: pull Probes out of Widow Mine splash unless detector + >=350 ranged cover
            (define gnd-enter?
              (or mine-quarantine-enter?
                  (and allow-gnd-raid-evac?
                       (pair? gnd-rs)
                       (or local-worker-dmg-48f?
                           (and has-stealth-raider? (not local-detector?))
                           (and adept-shade-window? (> shade-r-val 0.0) (< local-gnd-def-val (* 2.5 shade-r-val)))
                           (and adept-shade-window? (> adept-r-val 0.0) (< local-gnd-def-val (* 1.5 adept-r-val)))
                           (> gnd-r-val (* 0.85 eff-gnd-def-val))))))
            (define (hostile-list-beats-14t-def? elist [unavailable 0.0])
              (let-values ([(u-air-val u-gnd-val any-out-air? any-out-gnd?)
                            (for/fold ([av 0.0] [gv 0.0] [oa? #f] [og? #f]) ([e (in-list elist)])
                              (define es (canon-unit-sym e))
                              (define ev (raid-unit-val es))
                              (define efly? (or (eq? (hash-ref e 'flying? #f) #t)
                                                (sc2-unit-is-flying-sym? es)))
                              (define out? (raider-outranges-static? e))
                              (values (if efly? (+ av ev) av)
                                      (if efly? gv (+ gv ev))
                                      (or oa? (and efly? out?))
                                      (or og? (and (not efly?) out?))))])
                (define u-tot-val (+ u-air-val u-gnd-val))
                (define aa-def (if any-out-air? local-mobile-aa-def-val-14t local-aa-def-val-14t))
                (define gnd-def
                  (- (if any-out-gnd? local-mobile-gnd-def-val-14t local-gnd-def-val-14t)
                     unavailable))
                (define any-def (if (or any-out-air? any-out-gnd?) local-mobile-any-def-val-14t local-any-def-val-14t))
                (and (> u-tot-val 0.0)
                     (cond
                       [(= u-gnd-val 0.0) (< aa-def u-air-val)]
                       [(= u-air-val 0.0) (< gnd-def u-gnd-val)]
                       [else (or (< any-def u-tot-val)
                                 (< gnd-def u-gnd-val)
                                 (< aa-def u-air-val))]))))
            ;; The local mining list excludes leased fighters. Two wounded
            ;; defenders can look like an entire undefended mineral line.
            ;; Rotate them individually while their group holds contact.
            (define (covered-rotation?)
              (define (rotating? w)
                (and (wounded? w)
                     (or (recently-hit? w)
                         (following-evacuation? w frame
                           (hash-ref raid-evac-worker-ht (hash-ref w 'id) #f)))))
              (and melee-breach? (not local-worker-died-48f?)
                   (andmap rotating? local-ws)
                   (andmap (lambda (e) (eq? (canon-unit-sym e) 'zergling)) hostile-raiders-16)
                   (worker-screen? raid-enemy-grid front leased-def-set workers-by-id
                                   (length local-ws) (length hostile-raiders-16) worker-retry-sec)))
            (define univ-enter?
              (and (pair? entering-raiders)
                   (pair? (safer-adj-ths-for tid thx thy))
                   (let ([u-sup (for/sum ([e (in-list entering-raiders)])
                                  (univ-raider-supply (canon-unit-sym e)))])
                     (and (>= u-sup 3.0)
                          (not (covered-rotation?))
                          (or (hostile-list-beats-14t-def? entering-raiders)
                              ;; The first attackers can reach the workers while
                              ;; the rest of the wave is still crossing the perimeter.
                              ;; Use the same support check as after a casualty.
                              (and contact?
                                   (hostile-list-beats-14t-def? hostile-raiders-16 distant-ground-val)))))))
            (define first-death-enter?
              (and local-worker-died-48f?
                   (pair? hostile-raiders-16)
                   (hostile-list-beats-14t-def? hostile-raiders-16)))
            (define pre-breach-wall-enter?
              (and critical-wall-bldg
                   (pair? wall-attackers)
                   (or outer-base?
                       (>= (for/sum ([e (in-list wall-attackers)])
                             (univ-raider-supply (canon-unit-sym e)))
                           3.0)) ; pro-data: same minimum force as universal raid entry
                   (pair? (safer-adj-ths-for tid thx thy))
                   (let ([wb-val (for/sum ([e (in-list wall-attackers)])
                                   (raid-unit-val (canon-unit-sym e)))])
                     (> wb-val (* 1.05 local-any-def-val-14t))))) ; pro-data: >1.05x busting army collapsing <45% wall triggers pre-breach evac (#5197582)
            (when (and (not single-line?)
                       (or air-enter? gnd-enter? univ-enter? first-death-enter? pre-breach-wall-enter?))
              (hash-set! raid-evac-state-ht tid (vector frame #f thx thy (pending-raiders))))])
         (when (and (pair? arrivals) (not nuke-near-th?)
                    (not (hash-has-key? raid-evac-state-ht tid))
                    (not base-mine-quarantined?) (null? raiders-13.0)
                    (null? hostile-raiders-16) (not local-worker-dmg-48f?)
                    (for/and ([mp (in-list near-mps)])
                      (not (mineral-patch-in-hostile-effect-zone?
                            (hash-ref mp 'x) (hash-ref mp 'y) zoned-keepout-circles))))
           (for ([wid (in-list arrivals)]) (set-add! safe-arrivals wid)))
         ;; A favorable army comparison or a second raid can rule out
         ;; full evacuation even when a miner is already taking damage.
         (when (and local-worker-dmg-48f? (not nuke-near-th?)
                    (not single-line?)
                    (not (hash-has-key? raid-evac-state-ht tid))
                    (not (set-member? rotate-only tid)))
           (define exposed (exposed-miners local-ws))
           (unless (hash-empty? exposed)
             (hash-set! hit-with-cover tid exposed)
             (set-add! rotate-only tid)))))

     (when single-line?
       (for ([old-tid (in-list (hash-keys raid-evac-state-ht))])
         (release-raid-base-workers! old-tid)))

     (define (raid-point-has-enemy? px py rad [tower #f])
       (or (fp-grid-ormap-within
            raid-enemy-grid px py rad
            (lambda (ee d2)
              (define eu (fp-entry-unit ee))
              (and (hash? eu)
                   (not (rec-hallucination? eu))
                   (or (worker-combat-threat? eu (canon-unit-sym eu))
                       (widow-mine-sym? (canon-unit-sym eu)))
                   (not (and tower (tower-protects-workers? step-fp tower ee d2 px py)))))
            #:include-bldgs? #f)
           (ormap (lambda (at)
                    (<= (dist2d px py
                                (safe-fl (hash-ref at 'x 9999.0) 9999.0)
                                (safe-fl (hash-ref at 'y 9999.0) 9999.0))
                        rad))
                  enemy-auto-turrets-midlate)
           (ormap (lambda (qp) (<= (dist2d px py (car qp) (cdr qp)) 8.0)) quarantine-pts)))

     (define (raid-path-hazard-score sx sy px py)
       (+ (if (raid-point-has-enemy? (+ sx (* 0.35 (- px sx))) (+ sy (* 0.35 (- py sy))) 10.5) 1000.0 0.0)
          (if (raid-point-has-enemy? (+ sx (* 0.68 (- px sx))) (+ sy (* 0.68 (- py sy))) 10.5) 1000.0 0.0)))

     (define home-grid (and (hash? map-grids) (hash-ref map-grids 'our-ground-bfs #f)))
     ;; Enemy miners do not start a raid. During an escape they can block
     ;; the route or reach a stationary group before its next MOVE.
     (define worker-reach
       (+ melee-contact-radius (* worker-retry-sec (hash-ref (sc2-unit-combat-stats 'scv) 'speed))))
     (define (worker-pursuit? x y [radius worker-reach])
       (fp-grid-ormap-within
        raid-enemy-grid x y radius
        (lambda (e d2)
          (and (fp-entry-true-worker? e) (not (fp-entry-hallucination? e))
               (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1))) ; physics: visible units
        #:include-bldgs? #f))
     (define exposed? (make-worker-route-check step-fp home-grid #:circles effects #:siege-zones siege-zones))
     (define (route-exposed? x y tx ty #:escaping? [escaping? #f])
       (exposed? x y tx ty #:include-workers? #t #:escaping? escaping?))
     ;; The attention controller can issue an exact point or a minimap
     ;; click. Rounding across a tile boundary can change the entire detour.
     (define (move-exposed? x y tx ty #:escaping? [escaping? #f])
       (define qx (minimap-coordinate tx))
       (define qy (minimap-coordinate ty))
       (or (route-exposed? x y tx ty #:escaping? escaping?)
           (and (or (not (= tx qx)) (not (= ty qy)))
                (route-exposed? x y qx qy #:escaping? escaping?))))
     ;; A cohort already crossing to a clear base should not turn back
     ;; just because a shorter route reopened. Ignore superseded orders.
     (define (active-destination w tid)
       (define prior (hash-ref raid-evac-worker-ht (hash-ref w 'id 0) #f))
       (and prior (= (vector-ref prior 0) tid)
            (following-evacuation? w frame prior)
            (cons (vector-ref prior 2) (vector-ref prior 3))))

     (define (usable-patch? mp hx hy)
       (define x (hash-ref mp 'x))
       (define y (hash-ref mp 'y))
       (and (exact-positive-integer? (hash-ref mp 'id #f))
            (<= (dist2d x y hx hy) SC2-BASE-RESOURCE-RADIUS)
            (legal-mineral? x y (or (hash-ref mp 'mineral-contents #f) (hash-ref mp 'minerals 0)))
            (not (raid-point-has-enemy? x y 9.5)) ; physics: mineral raid radius
            (not (mineral-patch-in-hostile-effect-zone? x y zoned-keepout-circles))
            (for/and ([p (in-list active-nuke-pts)])
              (> (dist2d x y (car p) (cdr p)) 13.0)))) ; physics: nuke keep-out

     ;; Wounded miners can gather through a crowd of allied defenders.
     ;; Recheck the route before letting an active walk finish, even
     ;; after they have put some distance between themselves and the pack.
     (define (peel-patch w patches)
       (define x (hash-ref w 'x))
       (define y (hash-ref w 'y))
       (define (onscreen? u)
         (in-viewport-box? free-camera? eff-cam-x eff-cam-y (hash-ref u 'x) (hash-ref u 'y) 22.0 15.0))
       (define (clear? mp)
         (define tx (hash-ref mp 'x))
         (define ty (hash-ref mp 'y))
         (and (exact-positive-integer? (hash-ref mp 'id #f))
              (legal-mineral? tx ty (or (hash-ref mp 'mineral-contents #f) (hash-ref mp 'minerals 0)))
              (not (mineral-patch-in-hostile-effect-zone? tx ty zoned-keepout-circles))
              (not (route-exposed? x y tx ty #:escaping? #t))))
       (define active
         (and (memv (hash-ref w 'order-ability-id 0) '(166 295 298 1183 3666))
              (hash-ref w 'order-target-id #f)))
       ;; A Move would have to go around a friendly unit in the way.
       ;; Check the first worker diameter ahead, where a detour costs
       ;; the time we have left before the next melee hit.
       (define (blocked? mp)
         (define dx (- (hash-ref mp 'x) x))
         (define dy (- (hash-ref mp 'y) y))
         (define length2 (+ (sqr dx) (sqr dy)))
         (define r (unit-collision-radius (canon-unit-sym w)))
         (fp-grid-ormap-within
          (frame-perception-ally-ground-grid step-fp) x y melee-contact-radius
          (lambda (a d2)
            (define dot (+ (* dx (- (fp-entry-x a) x)) (* dy (- (fp-entry-y a) y))))
            (and (positive? dot) (not (fp-entry-hallucination? a))
                 (let ([t (min (/ dot length2) (/ (* 2.0 r) (sqrt length2)) 1.0)])
                   (<= (+ d2 (* t t length2) (* -2.0 t dot))
                       (sqr (+ r (unit-collision-radius (fp-entry-sym a))))))))
          #:include-bldgs? #f))
       (define (new-target)
         (define pack
           (filter (lambda (e)
                     (and (melee-raider? (fp-entry-sym e))
                          (not (fp-entry-hallucination? e))
                          (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1)))
                   (fp-grid-query-radius raid-enemy-grid x y melee-contact-radius #:include-bldgs? #f)))
         (and (pair? pack) (pair? (cdr pack))
              (for/fold ([best #f] [gap melee-contact-radius] #:result best)
                        ([mp (in-list patches)] #:when (onscreen? mp))
                (define clearance
                  (for/fold ([d +inf.0]) ([e (in-list pack)])
                    (min d (dist2d (hash-ref mp 'x) (hash-ref mp 'y) (fp-entry-x e) (fp-entry-y e)))))
                (if (and (> clearance gap) (blocked? mp) (clear? mp))
                    (values mp clearance)
                    (values best gap)))))
       (and (recently-hit? w) (wounded? w)
            (or (and active (hash-has-key? raid-evac-worker-ht (hash-ref w 'id))
                     (for/or ([mp (in-list patches)])
                       (and (eqv? active (hash-ref mp 'id #f)) (clear? mp) 'continue)))
                (and vp-fix-raid? (onscreen? w) (new-target)))))

     ;; Leave a safe stop only for a working base with a clear mining shuttle.
     (define (working-line? th)
       (define x (hash-ref th 'x))
       (define y (hash-ref th 'y))
       (and (completed-hall? th)
            (for/or ([mp (in-list (hash-ref patches-by-hall (cons x y) '()))]
                     #:when (usable-patch? mp x y))
              (define mx (hash-ref mp 'x))
              (define my (hash-ref mp 'y))
              (and (not (route-exposed? x y mx my))
                   (not (route-exposed? mx my x y))))))

     (define (receiving-line? th)
       (and (mineral-line-has-room? th) (working-line? th)))

     (define shelter-clearance 12.5) ; physics: local shelter clearance
     (define (safe-exit? px py safe? #:clearance? [clearance? #t])
       (and (placement:placement-in-playable-bounds? px py)
            (or (not map-grids) (placement:sc2-grid-pathable? map-grids px py #t))
            (or (not clearance?) (not (raid-point-has-enemy? px py shelter-clearance)))
            (not (mineral-patch-in-hostile-effect-zone? px py zoned-keepout-circles))
            (for/and ([p (in-list active-nuke-pts)])
              (> (dist2d px py (car p) (cdr p)) 13.0)) ; physics: nuke keep-out
            (safe? px py)))

     (define (pick-raid-evac-dest tid thx thy mcx mcy rcx rcy miners [step-away-from #f]
                                  #:raiders [raiders '()] #:pursuers [pursuers raiders]
                                  #:assess-rescue? [assess? #f]
                                  #:from-shelter? [resume? #f] #:sustained? [sustained? #f]
                                  #:avoid [avoid #f] #:flank [flank 0])
       ;; Use the moving cohort as the origin. The TownHall can be on the
       ;; other side of the attackers from the workers being evacuated.
       (define-values (sx sy)
         (if (null? miners)
             (values mcx mcy)
             (worker-group-origin home-grid miners)))
       (define (clear? x y)
         (and (not (and avoid (<= (dist2d x y (car avoid) (cdr avoid)) 2.5))) ; physics: minimap MOVE snapping
              (not (worker-pursuit? x y))
              (not (move-exposed? sx sy x y))))
       (define pursuit?
         (and (pair? miners) (pair? (cdr miners))
              (make-intercept-check (canon-unit-sym (car miners)) pursuers sx sy group-retry-sec)))
       (define (escape-clear? x y)
         (and (clear? x y) (not (and pursuit? (pursuit? x y)))))
       ;; For a local rotation, step outside attack range for one move retry
       ;; interval. Avoid sending one injured miner all the way to another base.
       (define local-step
         (and step-away-from
              (let* ([sym (canon-unit-sym step-away-from)]
                     [worker-sym (canon-unit-sym (car miners))]
                     [d (dist2d sx sy rcx rcy)]
                     [reach (+ (unit-collision-radius sym) (unit-collision-radius worker-sym)
                               (hash-ref (sc2-unit-combat-stats sym) 'ground-range))]
                     [step (* worker-retry-sec (hash-ref (sc2-unit-combat-stats worker-sym) 'speed))]
                     ;; During a sustained raid, leave room for the aircraft
                     ;; to advance for a full retry interval.
                     [buffer (if sustained?
                                 (max step (* worker-retry-sec (hash-ref (sc2-unit-combat-stats sym) 'speed)))
                                 step)])
                (and (> d 0.0)
                     (let* ([scale (/ (max step (- (+ reach buffer) d)) d)]
                            [px (+ sx (* scale (- sx rcx)))]
                            [py (+ sy (* scale (- sy rcy)))])
                       (define (exit x y)
                         (and (placement:placement-in-playable-bounds? x y)
                              (or (not map-grids) (placement:sc2-grid-pathable? map-grids x y #t))
                              (not (mineral-patch-in-hostile-effect-zone? x y zoned-keepout-circles))
                              (for/and ([p (in-list active-nuke-pts)])
                                (> (dist2d x y (car p) (cdr p)) 13.0)) ; physics: nuke keep-out
                              (clear? x y)
                              (cons x y)))
                       ;; Offset each exit by one firing radius. Keep the
                       ;; radial exit if either click would expose a miner.
                       (or (and (not (zero? flank))
                                (let* ([shift (/ (* flank reach) d)]
                                       [x (- px (* shift (- sy rcy)))]
                                       [y (+ py (* shift (- sx rcx)))])
                                  (and (for/and ([w (in-list miners)])
                                         (not (move-exposed? (hash-ref w 'x) (hash-ref w 'y)
                                                             x y #:escaping? #t)))
                                       (exit x y))))
                           (exit px py)))))))
       ;; A shifting enemy centroid can rotate the search past a
       ;; perfectly safe shelter. Keep the most supported confirmed
       ;; destination while workers are following it or resting there.
       (define shelter-votes
         (delay
           (define votes (make-hash))
           (for ([w (in-list miners)])
             (define prev (hash-ref raid-evac-worker-ht (hash-ref w 'id) #f))
             (when (and prev (= tid (vector-ref prev 0)) (<= 0 (vector-ref prev 1) frame))
               (define x (vector-ref prev 2))
               (define y (vector-ref prev 3))
               (when (or (following-evacuation? w frame prev)
                         (and (zero? (safe-int (hash-ref w 'order-ability-id 0)))
                              (<= (dist2d (hash-ref w 'x) (hash-ref w 'y) x y) 4.0))) ; physics: arrival radius
                 (hash-update! votes (cons x y) add1 0))))
           votes))
       (define (held-exit safe?)
         (for/fold ([best #f] [count 0] #:result best) ([(p n) (in-hash (force shelter-votes))])
           (if (and (> n count)
                    (not (hash-has-key? patches-by-hall p))
                    (safe? (car p) (cdr p)))
               (values p n)
               (values best count))))
       (define shelter
         (and (not resume?) (pair? miners)
              (air-raid-shelter
               step-fp sx sy rcx rcy raiders canon-unit-sym
               (lambda (x y tower)
                 (and (placement:placement-in-playable-bounds? x y)
                      (or (not map-grids) (placement:sc2-grid-pathable? map-grids x y #t))
                      (not (raid-point-has-enemy? x y 9.5 tower)) ; physics: mineral raid entry radius
                      ;; The dispatcher stops issuing MOVE within four tiles.
                      ;; Keep a safe arrival here while the raid continues.
                      (or (> (dist2d sx sy x y) 4.0) ; physics: evacuation arrival radius
                          (not (raid-point-has-enemy? sx sy 9.5 tower)))
                      (not (mineral-patch-in-hostile-effect-zone? x y zoned-keepout-circles))
                      (for/and ([p (in-list active-nuke-pts)])
                        (> (dist2d x y (car p) (cdr p)) 13.0)) ; physics: nuke keep-out
                      (clear? x y)))
               #:held-exit held-exit)))
       ;; Assess the whole evacuation once. A local shelter may buy time,
       ;; but it does not establish a way out to another base.
       (define attackers
         (and assess? (rescue-cohort? miners)
              (for/list ([e (in-list pursuers)]
                         #:do [(define sym (canon-unit-sym e))]
                         #:when (and (worker-combat-threat? e sym)
                                     (sc2-unit-can-attack-ground? sym)))
                sym)))
       (define rescue? (and (pair? attackers) (pair? (cdr attackers))))
       (define alternatives
         (if (or rescue? (not (or local-step shelter)))
             (safer-adj-ths-for tid thx thy) '()))
       (define clear-routes
         (filter (lambda (th)
                   (and (or (not resume?) (receiving-line? th))
                        (escape-clear? (hash-ref th 'x) (hash-ref th 'y))))
                 alternatives))
       (when (and rescue? (null? clear-routes))
         ;; With no walking route and more attacking supply than trapped
         ;; workers, a full mineral line can still be a safe landing.
         ;; Normal transfers continue to require spare mining capacity.
         (define overwhelmed?
           (> (for/sum ([sym (in-list attackers)]) (univ-raider-supply sym))
              (* (length miners) (sc2-unit-on-field-supply 'probe))))
         (define receivers (filter (if overwhelmed? working-line? receiving-line?) alternatives))
         (when (pair? receivers)
           (set! stranded-lines (cons (stranded-line miners receivers) stranded-lines))))
       ;; Keep nearly finished bases under protection. During an air raid,
       ;; use one as an exit only if every completed base is cut off.
       (define safe-adj-ths
         (if (and (pair? clear-routes) (not resume?)
                  (for/or ([e (in-list raiders)])
                    (define sym (canon-unit-sym e))
                    (and (sc2-unit-is-flying-sym? sym) (sc2-unit-can-attack-ground? sym)))
                  (ormap completed-hall? clear-routes))
             (filter completed-hall? clear-routes)
             clear-routes))
       (cond
         [local-step local-step]
         [shelter shelter]
         [(pair? safe-adj-ths)
          ;; Count actual moves, independent of selection order. A worker
          ;; joining late should not turn back everyone already on the way.
          (define continuing (and (pair? (cdr safe-adj-ths)) (make-hash)))
          (define group-size (max 1 (length miners)))
          (when continuing
            (for ([w (in-list miners)])
              (define pt (active-destination w tid))
              (when (and pt (not (route-exposed? (hash-ref w 'x) (hash-ref w 'y)
                                                 (hash-ref w 'order-target-x)
                                                 (hash-ref w 'order-target-y))))
                (hash-update! continuing pt add1 0))))
          (define (score oth)
            (define ox (safe-fl (hash-ref oth 'x base-x) base-x))
            (define oy (safe-fl (hash-ref oth 'y base-y) base-y))
            (define hazard (raid-path-hazard-score sx sy ox oy))
            ;; Only the workers without a matching move need a new route.
            ;; Keep the entire hazard penalty regardless of the group size.
            (define committed (if continuing (hash-ref continuing (cons ox oy) 0) 0))
            (+ hazard (/ (* (dist2d sx sy ox oy) (- group-size committed)) group-size)))
          (define best-th (argmin score safe-adj-ths))
          (cons (safe-fl (hash-ref best-th 'x base-x) base-x)
                (safe-fl (hash-ref best-th 'y base-y) base-y))]
         [resume? #f]
         [else
          (define safe-turrets
            (filter (lambda (ab)
                      (and (hash? ab)
                           (>= (safe-fl (hash-ref ab 'build-progress 1.0) 1.0) SC2-BUILD-COMPLETE-PROGRESS)
                           (memq (canon-struct-sym ab) '(missile-turret spore-crawler photon-cannon bunker))
                           (let ([tx0 (safe-fl (hash-ref ab 'x -9999.0) -9999.0)]
                                 [ty0 (safe-fl (hash-ref ab 'y -9999.0) -9999.0)])
                             (and (>= (dist2d rcx rcy tx0 ty0) 10.0)
                                  (not (raid-point-has-enemy? tx0 ty0 13.5))
                                  (escape-clear? tx0 ty0)))))
                    non-tumor-ally-bldgs))
          (define army-cus (frame-perception-ally-combat-units step-fp))
          (define army-pt
            (and (>= (length army-cus) 3)
                 (let* ([na (exact->inexact (length army-cus))]
                        [ax (/ (for/sum ([u (in-list army-cus)]) (safe-fl (hash-ref u 'x base-x) base-x)) na)]
                        [ay (/ (for/sum ([u (in-list army-cus)]) (safe-fl (hash-ref u 'y base-y) base-y)) na)])
                   (and (>= (dist2d rcx rcy ax ay) 10.0)
                        (not (raid-point-has-enemy? ax ay 13.5))
                        (escape-clear? ax ay)
                        (cons ax ay)))))
          (cond
            [(pair? safe-turrets)
             (define bt
               (argmin (lambda (ab)
                         (define btx0 (safe-fl (hash-ref ab 'x base-x) base-x))
                         (define bty0 (safe-fl (hash-ref ab 'y base-y) base-y))
                         (+ (dist2d thx thy btx0 bty0)
                            (raid-path-hazard-score sx sy btx0 bty0)))
                       safe-turrets))
             (define btx (safe-fl (hash-ref bt 'x base-x) base-x))
             (define bty (safe-fl (hash-ref bt 'y base-y) base-y))
             (define ang (atan (- bty rcy) (- btx rcx)))
             (cons (+ btx (* 2.0 (cos ang))) (+ bty (* 2.0 (sin ang))))]
            [army-pt army-pt]
            [else
             (define base-ang
               (cond
                 [(or (not (= sx rcx)) (not (= sy rcy))) (atan (- sy rcy) (- sx rcx))]
                 [(> (dist2d thx thy base-x base-y) 16.0) (atan (- base-y rcy) (- base-x rcx))]
                 [(> (dist2d thx thy rcx rcy) 0.5) (atan (- thy rcy) (- thx rcx))]
                 [else (atan (- thy mcy) (- thx mcx))]))
             (define (find-exit safe?)
               (for*/or ([r (in-list '(14.5 16.0 13.0 18.0 11.5))]
                         [da (in-list '(0.0 0.45 -0.45 0.90 -0.90 1.57 -1.57 3.14159))])
                 (define px (+ rcx (* r (cos (+ base-ang da)))))
                 (define py (+ rcy (* r (sin (+ base-ang da)))))
                 (and (safe-exit? px py safe?) (cons px py))))
             ;; A narrow shelf beside the workers can fall between all the
             ;; rays from the enemy center. Check one worker step locally
             ;; before accepting an interception or an unguarded exit.
             (define (short-exit #:second-step? [second? #f])
               (define speed (hash-ref (sc2-unit-combat-stats (canon-unit-sym (car miners))) 'speed))
               (define step (* speed worker-retry-sec (if second? 2 1)))
               (define octant (/ pi 4.0)) ; physics: cardinal and diagonal grid directions
               (define away (round (/ base-ang octant)))
               (for/or ([offset (in-list '(0 1 -1 2 -2))])
                 (define heading (* octant (+ away offset)))
                 (define px (+ 0.5 (floor (+ sx (* step (cos heading))))))
                 (define py (+ 0.5 (floor (+ sy (* step (sin heading))))))
                 ;; At a minimap rounding boundary, opposite halves of
                 ;; one walkable tile can send the group on different routes.
                 (define (try x y)
                   (and (safe-exit? x y escape-clear? #:clearance? (not second?)) (cons x y)))
                 (or (try px py)
                     (and second?
                          (for*/or ([x (in-list (list px (- px 0.25) (+ px 0.25)))] ; physics: half-tile centers
                                    [y (in-list (list py (- py 0.25) (+ py 0.25)))]
                                    #:when (or (not (= (minimap-coordinate x) (minimap-coordinate px)))
                                               (not (= (minimap-coordinate y) (minimap-coordinate py)))))
                            (try x y))))))
             (define group? (and (pair? miners) (pair? (cdr miners)) (not step-away-from)))
             ;; A ring around the attackers can land inside the workers'
             ;; arrival radius. Search from the workers before settling
             ;; for a click that leaves them in the same pocket.
             (define (new-exit)
               (define pt (find-exit escape-clear?))
               (and pt
                    (or (and group?
                             (<= (dist2d sx sy (car pt) (cdr pt)) 4.0) ; physics: evacuation arrival radius
                             (for/or ([turn (in-list '(0 1 -1 2 -2))]) ; geometry: outward half circle
                               (define heading (+ base-ang (* turn (/ pi 4.0))))
                               (define px (+ sx (* shelter-clearance (cos heading))))
                               (define py (+ sy (* shelter-clearance (sin heading))))
                               (and (safe-exit? px py escape-clear?) (cons px py))))
                        pt)))
             (or (and group? (held-exit (lambda (x y) (safe-exit? x y escape-clear?))))
                 (new-exit)
                 (and group? (short-exit))
                 (and pursuit? (find-exit clear?))
                 ;; When a wall cuts off the distant exits, check the
                 ;; second worker step for an open shelf. Keep the weapon,
                 ;; pursuit and terrain checks even inside the raid perimeter.
                 (and group? (short-exit #:second-step? #t))
                 ;; A second choice must improve on the original escape.
                 avoid
                 ;; Relax the shelter clearance before relaxing the
                 ;; route. A nearby tile across a cliff can send the
                 ;; entire line back through the attacking army.
                 (for*/fold ([first #f] [clear-exit #f] #:result (or clear-exit first))
                            ([r (in-list '(14.5 13.0 16.0 11.5))]
                             [da (in-list '(0.0 0.45 -0.45 0.90 -0.90 1.57 -1.57 3.14159))]
                             #:break clear-exit)
                   (define px (+ rcx (* r (cos (+ base-ang da)))))
                   (define py (+ rcy (* r (sin (+ base-ang da)))))
                   (define pt
                     (and (placement:placement-in-playable-bounds? px py)
                          (or (not map-grids) (placement:sc2-grid-pathable? map-grids px py #t))
                          (not (worker-pursuit? px py))
                          (cons px py)))
                   (values (or first pt)
                           (and pt (not (move-exposed? sx sy px py #:escaping? #t)) pt)))
                 (cons (+ rcx (* 14.5 (cos base-ang))) (+ rcy (* 14.5 (sin base-ang)))))])]))

     ;; Dispatch batched box-select MOVE (16) for each actively evacuated multi-base mineral line
     ;; A single MOVE to the spare base can funnel a whole mineral line
     ;; into one missile. Fan out only when the visible Mine threatens
     ;; the group now and both exits lead away from it.
     (define (nearest-raid-mine worker cx cy)
       (define stats (sc2-unit-combat-stats 'widow-mine-burrowed))
       (define reach (+ (hash-ref stats 'ground-range) (hash-ref stats 'radius)
                        (unit-collision-radius (canon-unit-sym worker))))
       (fp-grid-nearest
        raid-enemy-grid cx cy reach #:include-bldgs? #f
        #:pred (lambda (e)
                 (and (widow-mine-sym? (fp-entry-sym e))
                      (not (fp-entry-hallucination? e))
                      (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1)))))
     (define (mine-escape-groups workers cx cy thx thy)
       (define mine (nearest-raid-mine (car workers) cx cy))
       (and mine
            (let* ([mx (fp-entry-x mine)] [my (fp-entry-y mine)]
                   [ax (- cx mx)] [ay (- cy my)]
                   [radius 12.5]) ; physics: raid exit clearance from the Mine
              (define-values (left right)
                (partition (lambda (w)
                             (> (* ax (- (hash-ref w 'y) cy))
                                (* ay (- (hash-ref w 'x) cx))))
                           workers))
              (define (exit group sign)
                (define angle (+ (atan ay ax) (* sign (/ pi 4)))) ; physics: perpendicular escape lanes
                (define px (+ mx (* radius (cos angle))))
                (define py (+ my (* radius (sin angle))))
                (and (placement:placement-in-playable-bounds? px py)
                     (or (not map-grids) (placement:sc2-grid-pathable? map-grids px py #t))
                     (not (worker-pursuit? px py))
                     (not (raid-point-has-enemy? px py 9.5)) ; physics: raid entry radius
                     (not (mineral-patch-in-hostile-effect-zone? px py zoned-keepout-circles))
                     (for/and ([p (in-list active-nuke-pts)])
                       (> (dist2d px py (car p) (cdr p)) 13.0)) ; physics: nuke keep-out
                     (for/and ([w (in-list group)])
                       (define x (hash-ref w 'x))
                       (define y (hash-ref w 'y))
                       (define dx (- px x))
                       (define dy (- py y))
                       (and (>= (+ (* dx (- x mx)) (* dy (- y my))) 0.0)
                            ;; Do not cut across the source TownHall.
                            (>= (+ (* dx (- x thx)) (* dy (- y thy))) 0.0)
                            (not (move-exposed? x y px py))))
                     (cons group (cons px py))))
              (and (pair? left) (pair? right)
                   (let ([a (exit left 1)] [b (exit right -1)])
                     (and a b (list a b)))))))

     (for ([(tid raid-state) (in-hash raid-evac-state-ht)])
       (define bmeta (hash-ref base-meta-ht tid #f))
       (when (vector? bmeta)
         (define thx (vector-ref bmeta 0))
         (define thy (vector-ref bmeta 1))
         (define mcx (vector-ref bmeta 2))
         (define mcy (vector-ref bmeta 3))
         (define pursuer (hash-ref split-evac tid #f))
         (define-values (mining local-ws)
           (if pursuer
               (partition (air-return-safe? pursuer) (vector-ref bmeta 4))
               (values '() (vector-ref bmeta 4))))
         ;; Keep the raid open and leave injured or targeted workers
         ;; under evacuation control. Only release our own reservations.
         (for ([w (in-list mining)])
           (define tag (hash-ref w 'id))
           (define old (hash-ref raid-evac-worker-ht tag #f))
           (when (and old (= tid (vector-ref old 0)))
             (hash-remove! raid-evac-worker-ht tag)
             (hash-set! rel-def-ht tag frame)))
         (define raiders-now (if (pair? (vector-ref bmeta 5)) (vector-ref bmeta 5) (vector-ref bmeta 6)))
         ;; Keep reservations through a short loss of contact. A quiet
         ;; observation alone must not send sheltered workers to a new base.
         (define clearing? (and (vector-ref raid-state 1) (null? raiders-now)))
         (define-values (rcx rcy)
           (if (pair? raiders-now)
               (let ([nr (exact->inexact (length raiders-now))])
                 (values (/ (for/sum ([e (in-list raiders-now)]) (safe-fl (hash-ref e 'x mcx) mcx)) nr)
                         (/ (for/sum ([e (in-list raiders-now)]) (safe-fl (hash-ref e 'y mcy) mcy)) nr)))
               (values mcx mcy)))
         ;; A siege unit can trigger evacuation alone. Include the full
         ;; perimeter when checking who can cut off the escaping workers.
         (define (escape-destination ws [avoid #f] #:assess-rescue? [assess? #f])
           (pick-raid-evac-dest tid thx thy mcx mcy rcx rcy ws #:avoid avoid
                                #:assess-rescue? assess?
                                #:raiders raiders-now #:pursuers (vector-ref bmeta 6)))
         (define dst-xy
           (and (not clearing?) (escape-destination local-ws #:assess-rescue? (eq? race 'Protoss))))
         (define dx-tgt (and dst-xy (car dst-xy)))
         (define dy-tgt (and dst-xy (cdr dst-xy)))
         ;; A worker released by the defense squad during lost contact
         ;; may have no evacuation order yet. Keep it out of saturation
         ;; until we can confirm the withdrawal or plan another escape.
         (for ([w (in-list local-ws)])
           (define wid (hash-ref w 'id))
           (if clearing?
               (set-add! raid-evac-active-wset wid)
               (reserve-evac-worker! wid tid))
           (hash-remove! rel-def-ht wid))
         ;; A MOVE can stall in a crowd. Retry toward the same base with
         ;; a mineral walk only after a confirmed MOVE and a clear route.
         (define walk-batches (make-hasheq))
         (define melee? (delay (ormap (lambda (e) (melee-raider? (canon-unit-sym e))) (vector-ref bmeta 6))))
         (define walk-targets (make-hash))
         ;; Observation order changes during a camera visit. Prefer the
         ;; near side of the line with a stable tie break.
         (define (walk-patch hall)
           (hash-ref! walk-targets hall
             (lambda ()
               (for/fold ([best #f] [cost +inf.0] #:result best)
                         ([mp (in-list (hash-ref patches-by-hall hall '()))]
                          #:when (usable-patch? mp (car hall) (cdr hall)))
                 (define d (dist2d thx thy (hash-ref mp 'x) (hash-ref mp 'y)))
                 (if (or (< d cost) (and (= d cost) (< (hash-ref mp 'id) (hash-ref best 'id))))
                     (values mp d)
                     (values best cost))))))
         (define clear-halls
           (delay (for/list ([th (in-list (safer-adj-ths-for tid thx thy))])
                    (cons (hash-ref th 'x) (hash-ref th 'y)))))
         ;; A short local escape can expose a crossing for less than a
         ;; group retry. Only redirect a confirmed move to a temporary
         ;; point. Keep ongoing transfers to another hall intact.
         (define transfer-open?
           (delay (and (member dst-xy (force clear-halls))
                       (hash-has-key? patches-by-hall dst-xy))))
         (define (selectable? w)
           (and vp-fix-raid?
                (in-viewport-box? free-camera? eff-cam-x eff-cam-y
                                  (safe-fl (hash-ref w 'x thx) thx)
                                  (safe-fl (hash-ref w 'y thy) thy)
                                  22.0 15.0)))
         ;; An idle group sheltering behind minerals has no mining route.
         ;; Compare a crossing past one slow shooter with the force at home.
         (define (can-cross? w tx ty)
           (define guard #f)
           (define (blocks? entry)
             (define e (fp-entry-unit entry))
             (define sym (fp-entry-sym entry))
             (cond
               [guard (not (eq? guard entry))]
               [(or (fp-entry-bldg? entry) (fp-entry-air? entry)
                    (not (can-rotate-past? e (list w)))) #t]
               [else
                ;; Estimate time across the weapon diameter at worker speed.
                ;; Assume an immediate shot and no healing on the way out.
                (define miner (canon-unit-sym w))
                (define reach (+ (hash-ref (sc2-unit-combat-stats sym) 'ground-range)
                                 (unit-collision-radius miner) (unit-collision-radius sym)))
                (define seconds (/ (* 2.0 reach) (hash-ref (sc2-unit-combat-stats miner) 'speed)))
                (define shots (add1 (floor (/ seconds (sc2-weapon-spec-period (sc2-ground-weapon sym))))))
                (set! guard entry)
                (>= (* shots (worker-volley-damage e sym w)) (rec-total-hp-sh w))]))
           ;; The actual click may land on a different side of a ramp.
           ;; Share the guard across both paths and all their bends.
           (define (safe? x y)
             (and (not (worker-pursuit? x y))
                  (not (exposed? (hash-ref w 'x) (hash-ref w 'y) x y
                                 #:include-workers? #t #:threat? blocks?))))
           (and (safe? tx ty) (safe? (minimap-coordinate tx) (minimap-coordinate ty))))
         (define working-exits
           (delay (for/list ([h (in-list (safer-adj-ths-for tid thx thy))] #:when (working-line? h))
                    (cons (hash-ref h 'x) (hash-ref h 'y)))))
         (define due-ws '())
         (define stopped-ws '())
         (define sheltered '())
         (define waiting-at-cover '())
         (define danger-radius
           (if (ormap (lambda (e) (long-range-raid-sym? (canon-unit-sym e))) raiders-now)
               14.5
               10.5))
         (for ([wid (in-list (hash-keys raid-evac-worker-ht))])
           (define wv (hash-ref raid-evac-worker-ht wid #f))
           (when (and (vector? wv) (= (vector-ref wv 0) tid))
             (define w (hash-ref workers-by-id wid #f))
             (cond
               [(or (not w)
                    (set-member? claimed-builders wid)
                    (set-member? leased-def-set wid)
                    (set-member? proxy-wset-all wid))
                (hash-remove! raid-evac-worker-ht wid)]
               [else
                (define wx (safe-fl (hash-ref w 'x thx) thx))
                (define wy (safe-fl (hash-ref w 'y thy) thy))
                (define w-ab (safe-int (hash-ref w 'order-ability-id 0) 0))
                (define last-cf (vector-ref wv 1))
                (define eff-cf (if (< frame last-cf) -1000 last-cf))
                (define in-danger-zone?
                  (or (<= (dist2d wx wy thx thy) 12.0)
                      (<= (dist2d wx wy mcx mcy) 12.0)
                      (and (pair? raiders-now)
                           (<= (dist2d wx wy rcx rcy) danger-radius))))
                ;; A confirmed move into new fire cannot wait for the
                ;; normal group retry, even when the new shelter is near.
                (define active (and (not clearing?) (active-destination w tid)))
                (define from-cover? (and active (equal? wv (hash-ref previous-departures wid #f))))
                (define stalled-crossing?
                  (and active (or in-danger-zone? from-cover?) (pinned? wid wv wx wy w)))
                ;; A resumed Move is subject to the same exposure test on
                ;; every frame. A stall or new threat ends the exception.
                (define departing?
                  (and from-cover? (not stalled-crossing?)
                       (not (base-under-mine-quarantine? tid))
                       (member active (force working-exits))
                       (can-cross? w (hash-ref w 'order-target-x) (hash-ref w 'order-target-y))))
                (when departing? (hash-set! departures wid wv))
                (define cut-off?
                  (and active in-danger-zone? (not departing?)
                       (route-exposed? wx wy (hash-ref w 'order-target-x) (hash-ref w 'order-target-y)
                                       #:escaping? #t)))
                (define retry?
                  (and (not clearing?)
                       (or cut-off?
                           ;; A newly clear mining route can improve a safe
                           ;; escape. Use the current view for an early turn.
                           ;; Keep urgent visits for a cut-off or stalled move.
                           (and active in-danger-zone?
                                (or stalled-crossing? (selectable? w))
                                (not (hash-has-key? patches-by-hall active))
                                (force transfer-open?)
                                (not (move-exposed? wx wy dx-tgt dy-tgt)))
                           (>= (- frame eff-cf) (SC2-SECONDS->FRAMES group-retry-sec))
                           (and (>= (- frame eff-cf) (SC2-SECONDS->FRAMES worker-retry-sec))
                                (not (= w-ab 16))
                                ;; After a confirmed group escape, a stopped
                                ;; miner outside weapon reach can wait for
                                ;; its group. Interrupt active shuttles now.
                                (or (not (zero? w-ab))
                                    (not (hash-has-key? attempts wid))
                                    (raid-point-has-enemy? wx wy danger-radius)
                                    (worker-pursuit? wx wy melee-contact-radius))))))
                ;; Preserve a confirmed crossing while it remains clear, even
                ;; when a tower is still closer than the receiving hall.
                (define crossing?
                  (and retry? active (not cut-off?)
                       (let ([x (hash-ref w 'order-target-x)] [y (hash-ref w 'order-target-y)])
                         (define (clear? x y) (not (or (worker-pursuit? x y) (route-exposed? wx wy x y))))
                         (if (hash-has-key? patches-by-hall active)
                             (and (or (not (member dst-xy (force clear-halls)))
                                      (not (clear? dx-tgt dy-tgt)))
                                  (member active (force clear-halls))
                                  (clear? x y))
                             (and (not (clear? dx-tgt dy-tgt)) (safe-exit? x y clear?))))))
                (define due-cmd?
                  (and retry? in-danger-zone? (not departing?) (or (not crossing?) stalled-crossing?)
                       ;; A nearby idle worker has arrived. A miner with an
                       ;; active shuttle can still walk back into the raid.
                       (or cut-off? (> (dist2d wx wy dx-tgt dy-tgt) 4.0)
                           (memv w-ab '(166 167 295 296 298 299 1183 1184 3666 3667)))))
                ;; Return safe arrivals to normal saturation. Keep the source
                ;; offline and retain workers that are still exposed or en route.
                (cond
                  [(and (not in-danger-zone?) (set-member? safe-arrivals wid))
                   (hash-remove! raid-evac-worker-ht wid)]
                  [else
                   (set-add! raid-evac-active-wset wid)
                   (hash-remove! rel-def-ht wid)
                   ;; The raid center can stay at the hall while a few enemies
                   ;; pursue workers beyond the line. Leave active moves alone.
                   (when (and retry? (zero? w-ab) (not in-danger-zone?)
                              (raid-point-has-enemy? wx wy danger-radius))
                     (set! stopped-ws (cons w stopped-ws)))
                   ;; A confirmed move can stop in transit, or lead to a
                   ;; newly occupied hall long after leaving the source.
                   ;; Resume only towards a clear, working mineral line.
                   (when (and retry? (not due-cmd?)
                              (>= eff-cf 0) (>= (vector-length wv) 4)
                              (real? (vector-ref wv 2)) (real? (vector-ref wv 3))
                              (>= (- frame eff-cf) (SC2-SECONDS->FRAMES group-retry-sec))
                              (not (set-member? safe-arrivals wid)))
                     (define tx (vector-ref wv 2))
                     (define ty (vector-ref wv 3))
                     (define hall (cons tx ty))
                     (define nearby? (<= (dist2d wx wy tx ty) 4.0)) ; physics: arrival radius
                     (define quiet? (not (raid-point-has-enemy? wx wy danger-radius)))
                     (cond
                       [(hash-has-key? patches-by-hall hall)
                        (when (and quiet? (not in-danger-zone?)
                                   (or (and (zero? w-ab) (not nearby?))
                                       (and active
                                            (or (not (member hall (force clear-halls)))
                                                (route-exposed? wx wy tx ty)))))
                          (set! sheltered (cons w sheltered)))]
                       [(and (zero? w-ab) nearby?)
                        ;; Include the exposed side in the group route check.
                        ;; Pursued stragglers outside the line have their own exit.
                        (when (or quiet? in-danger-zone?)
                          (set! waiting-at-cover (cons w waiting-at-cover)))
                        (when quiet? (set! sheltered (cons w sheltered)))]))
                   (when due-cmd?
                     ;; A gather changes the worker's collision behavior.
                     ;; Keep its actual patch while the route is safe, even
                     ;; if the group has since picked a different shelter.
                     (define hall
                       (and (>= eff-cf 0) (>= (vector-length wv) 4)
                            (cons (vector-ref wv 2) (vector-ref wv 3))))
                     (define patch
                       (and hall (member hall (force clear-halls))
                            (cond
                              ;; A clear patch does not make an exposed MOVE safe.
                              [(and active (not cut-off?) (force melee?)) (walk-patch hall)]
                              [(memv w-ab '(166 295 298 1183 3666))
                               (define target (hash-ref w 'order-target-id #f))
                               (for/first ([mp (in-list (hash-ref patches-by-hall hall '()))]
                                           #:when (and (eqv? target (hash-ref mp 'id #f))
                                                       (usable-patch? mp (car hall) (cdr hall))))
                                 mp)]
                              [else #f])))
                     (cond
                       [(and patch (not (route-exposed? wx wy (hash-ref patch 'x) (hash-ref patch 'y))))
                        (when stalled-crossing?
                          (hash-update! walk-batches patch (lambda (tags) (cons wid tags)) null))]
                       [(not crossing?) (set! due-ws (cons w due-ws))]))])])))

         (for ([(mp walk-tags) (in-hash walk-batches)])
           (set! out-intents
                 (cons (make-mld-intent
                        #:source 'macro-scout #:priority 0
                        #:squad-or-group-id (string->symbol (format "raid-walk-~a" tid))
                        #:unit-tags walk-tags #:ability-id 3666 #:target-kind 'unit
                        #:target-unit-tag (hash-ref mp 'id)
                        #:target-x (hash-ref mp 'x) #:target-y (hash-ref mp 'y))
                       out-intents)))

         ;; A clear path from the center can cross fire from one flank.
         ;; Check each member against both the exact and rounded routes.
         (define (escape-groups workers target)
           (define (stalled? w pt)
             (define wid (hash-ref w 'id))
             (define attempt (hash-ref attempts wid #f))
             (define (same? order) (and order (evac-target? (car pt) (cdr pt) order)))
             (and attempt
                  (eq? (escape-attempt-order attempt) (hash-ref raid-evac-worker-ht wid #f))
                  (zero? (hash-ref w 'order-ability-id 0))
                  (not (member pt (force clear-halls)))
                  (at-origin? w attempt)
                  (or (same? (escape-attempt-order attempt)) (same? (escape-attempt-previous attempt)))))
           (define (clear? w pt)
             (and (not (stalled? w pt))
                  (not (move-exposed? (hash-ref w 'x) (hash-ref w 'y) (car pt) (cdr pt)
                                       #:escaping? #t))))
           (define occupied? (worker-pursuit? (car target) (cdr target)))
           (define-values (direct exposed)
             (if occupied? (values '() workers) (partition (lambda (w) (clear? w target)) workers)))
           (define second (and (pair? exposed) (escape-destination exposed target)))
           (define-values (ready blocked)
             (if (and second (not (equal? second target)))
                 (partition (lambda (w) (clear? w second)) exposed)
                 (values '() exposed)))
           ;; A miner already moving on the opposite side of a hazard
           ;; can need a retry. Do not let it shift the search origin for
           ;; workers still waiting for their first safe click.
           (define waiting
             (and (pair? ready)
                  (filter-not (lambda (w) (active-destination w tid)) blocked)))
           (define shared
             (and (pair? waiting)
                  (let ([pt (escape-destination waiting)])
                    (and pt (not (equal? pt target)) (not (equal? pt second))
                         (safe-exit? (car pt) (cdr pt)
                                     (lambda (x y) (not (worker-pursuit? x y)))
                                     #:clearance? #f)
                         (andmap (lambda (w) (clear? w pt)) ready)
                         (andmap (lambda (w) (clear? w pt)) waiting)
                         pt))))
           (define alternate (or shared second))
           (define split (if shared (append ready waiting) ready))
           (cond
             [(and (pair? direct) (pair? split))
              ;; Terrain can bend both routes around the same obstacle.
              ;; When either is clear, keep the opening click pointed
              ;; away from the closest Mine so a lock leaves the crowd.
              (define (prefer-alternate? w)
                (define x (hash-ref w 'x))
                (define y (hash-ref w 'y))
                (define mine (nearest-raid-mine w x y))
                (define (outward pt)
                  (+ (* (- x (fp-entry-x mine)) (- (car pt) x))
                     (* (- y (fp-entry-y mine)) (- (cdr pt) y))))
                (and mine (< (outward target) 0.0) (>= (outward alternate) 0.0)
                     (clear? w alternate)))
              (define-values (redirect stay)
                (if (base-under-mine-quarantine? tid)
                    (partition prefer-alternate? direct)
                    (values '() direct)))
              (append (if (pair? stay) (list (cons stay target)) '())
                      (list (cons (append redirect split) alternate)))]
             [(pair? direct) (list (cons direct target))]
             [(pair? split) (list (cons split alternate))]
             [(null? (cdr workers)) '()]
             [else
              ;; Stranded workers on opposite sides of a threat can have
              ;; no shared exit. Search from each side of their widest axis
              ;; and keep the same two selections and per-worker checks.
              (define (extent key)
                (define-values (lo hi)
                  (for/fold ([lo +inf.0] [hi -inf.0]) ([w (in-list workers)])
                    (define x (hash-ref w key))
                    (values (min lo x) (max hi x))))
                (values (- hi lo) (* 0.5 (+ lo hi))))
              (define-values (width mid-x) (extent 'x))
              (define-values (height mid-y) (extent 'y))
              (define-values (a b)
                (partition (if (> width height)
                               (lambda (w) (< (hash-ref w 'x) mid-x))
                               (lambda (w) (< (hash-ref w 'y) mid-y)))
                           workers))
              (for/list ([side (in-list (list a b))]
                         #:when (and (pair? a) (pair? b))
                         #:do [(define pt (escape-destination side target))]
                         #:when (and pt (not (equal? pt target)))
                         #:do [(define ready (filter (lambda (w) (clear? w pt)) side))]
                         #:when (pair? ready))
                (cons ready pt))]))
         ;; Avoid peeling off a few workers and drawing fire into the
         ;; rest of the line. Wait until most can leave together.
         (define (together? group)
           (and (pair? group) (pair? (cdr group)) (> (* 2 (length group)) (length local-ws))))
         (define (leave-shelter ws)
           (define pressure
             (for/sum ([e (in-list (vector-ref bmeta 6))]
                       #:do [(define sym (canon-unit-sym e))]
                       #:when (and (worker-combat-threat? e sym)
                                   (sc2-unit-can-attack-ground? sym)
                                   (not (sc2-unit-is-flying-sym? sym))))
               (sc2-unit-on-field-supply sym)))
           (and (together? ws) (< (length ws) pressure)
                (not (base-under-mine-quarantine? tid))
                (let-values ([(x y) (worker-group-origin home-grid ws)])
                  (define pursuit? (make-intercept-check (canon-unit-sym (car ws))
                                                         (vector-ref bmeta 6) x y group-retry-sec))
                  (for/or ([pt (in-list (force working-exits))]
                           #:do [(define tx (car pt)) (define ty (cdr pt))]
                           #:when (and (> (dist2d x y tx ty) SC2-BASE-RESOURCE-RADIUS)
                                       (not (and pursuit? (pursuit? tx ty)))))
                    (define ready (filter (lambda (w) (can-cross? w tx ty)) ws))
                    (and (together? ready) (cons ready pt))))))
         (define (dispatch-escape! due-ws dst-xy suffix #:from-cover? [from-cover? #f])
           (define-values (on-vp-ws off-vp-ws)
             (partition selectable? due-ws))
           (define nd (exact->inexact (length due-ws)))
           (define wcx (/ (for/sum ([w (in-list due-ws)]) (safe-fl (hash-ref w 'x mcx) mcx)) nd))
           (define wcy (/ (for/sum ([w (in-list due-ws)]) (safe-fl (hash-ref w 'y mcy) mcy)) nd))
           (define cam-near-line? (<= (dist2d eff-cam-x eff-cam-y wcx wcy) 6.5))
           (define on-vp-imminent?
             (and (pair? on-vp-ws)
                  (or (>= (length on-vp-ws) (min 4 (length due-ws)))
                      cam-near-line?
                      (ormap (lambda (w)
                               (<= (- frame (hash-ref ally-dmg-frame-ht (hash-ref w 'id 0) -9999))
                                   (SC2-SECONDS->FRAMES 2.14)))
                             on-vp-ws))))
           ;; A blocked group can keep reserving the camera after every
           ;; escape was vetoed. Check the same routes before requesting a
           ;; visit. A worker still needs a fresh check after the camera moves.
           (define (plans ws)
             (or (and (pair? (cdr ws))
                      (base-under-mine-quarantine? tid)
                      (mine-escape-groups ws wcx wcy thx thy))
                 (if from-cover?
                     ;; The two possible clicks were checked for each tag.
                     (if (together? ws)
                         (list (cons ws dst-xy)) '())
                     (escape-groups ws dst-xy))))
           (define groups (and on-vp-imminent? (plans on-vp-ws)))
           (cond
             [(pair? groups)
              (define cam-tx (if (>= (length off-vp-ws) 4) wcx eff-cam-x))
              (define cam-ty (if (>= (length off-vp-ws) 4) wcy eff-cam-y))
              (set! out-cam-bids
                    (cons (mld-camera-spec 'raid-evac cam-tx cam-ty 1.24 #t (if (>= (length off-vp-ws) 4) 16 8))
                          out-cam-bids))
              ;; A pending alternate exit must keep its own minimap cooldown
              ;; after the direct group has gone. Two-way Mine fans still
              ;; use one slot per wing, even when both exits are new.
              (define alternate-only?
                (and (null? (cdr groups)) (not (equal? (cdar groups) dst-xy))))
              (for ([group (in-list groups)] [index (in-naturals)])
                (define evac-tags (map (lambda (w) (hash-ref w 'id 0)) (car group)))
                (define tx (cadr group))
                (define ty (cddr group))
                (for ([ewid (in-list evac-tags)])
                  (when from-cover?
                    (hash-set! departures ewid (vector tid frame tx ty)))
                  (set! out-raid-commits (cons (vector ewid tid tx ty) out-raid-commits)))
                (set! out-intents
                      (cons (make-mld-intent
                             #:source 'macro-scout #:priority 0
                             #:squad-or-group-id
                             (string->symbol (format "raid-evac-~a~a~a" tid suffix
                                                     (if (or alternate-only? (positive? index)) "-split" "")))
                             #:unit-tags evac-tags
                             #:ability-id 16 #:target-kind 'point
                             #:target-x tx #:target-y ty)
                            out-intents)))]
             [else
              (define pending (if on-vp-imminent? off-vp-ws due-ws))
              (when (pair? pending)
                (define ready (append-map car (plans pending)))
                (when (pair? ready)
                  (define-values (cx cy) (worker-group-origin home-grid ready))
                  (set! out-cam-bids
                        (cons (mld-camera-spec 'raid-evac cx cy 1.24 #t 16)
                              out-cam-bids))))]))
         (when (pair? due-ws) (dispatch-escape! due-ws dst-xy ""))
         (when (pair? sheltered)
           (define target
             (pick-raid-evac-dest tid thx thy mcx mcy rcx rcy sheltered
                                  #:raiders raiders-now #:pursuers (vector-ref bmeta 6)
                                  #:from-shelter? #t))
           (unless target
             (define escape
               (and (pair? waiting-at-cover) (leave-shelter waiting-at-cover)))
             (when escape (dispatch-escape! (car escape) (cdr escape) "-resume" #:from-cover? #t)))
           (when target
             (define ready
               (for/list ([w (in-list sheltered)]
                          #:do [(define x (hash-ref w 'x)) (define y (hash-ref w 'y))]
                          #:when (> (dist2d x y (car target) (cdr target)) 4.0) ; physics: arrival radius
                          #:unless (route-exposed? x y (car target) (cdr target)))
                 w))
             (when (pair? ready) (dispatch-escape! ready target "-resume"))))
         ;; Recheck the path from the stopped workers. Their original line
         ;; can be on the other side of the attackers by now.
         (when (pair? stopped-ws)
           (define target (escape-destination stopped-ws))
           ;; The last resort for a trapped line may lead back through
           ;; the pursuers for a worker already on the far side.
           (define need-move
             (for/list ([w (in-list stopped-ws)]
                        #:do [(define x (hash-ref w 'x)) (define y (hash-ref w 'y))]
                        #:when (> (dist2d x y (car target) (cdr target)) 4.0) ; physics: arrival radius
                        #:unless (route-exposed? x y (car target) (cdr target)))
               w))
           (when (pair? need-move) (dispatch-escape! need-move target "-pursuit")))))

     ;; Individual rotations have no whole-base evacuation state. Release
     ;; their reservations when cover or the raider disappears.
     (unless single-line?
       (for ([tid (in-set (for/seteqv ([v (in-hash-values raid-evac-worker-ht)]
                                       #:when (vector? v))
                            (vector-ref v 0)))]
             #:unless (or (set-member? rotate-only tid) (hash-has-key? raid-evac-state-ht tid)))
         (release-raid-base-workers! tid)))
     (unless prepool-pure-wr-surround-override?
       (for ([th (in-list ready-gnd-ths)]
             #:when (or single-line? (set-member? rotate-only (hash-ref th 'id))))
         (define tid (hash-ref th 'id 0))
         (define bmeta (hash-ref base-meta-ht tid #f))
         (define hit-only (hash-ref hit-with-cover tid #f))
         (define exposed
           (or hit-only (exposed-miners (if (vector? bmeta) (vector-ref bmeta 4) '()))))
         (define raiders-now
           (and (vector? bmeta)
                (cond
                  [hit-only (hash-values exposed)]
                  [(pair? (vector-ref bmeta 5)) (vector-ref bmeta 5)]
                  [(not (hash-empty? exposed)) (hash-values exposed)]
                  [else (vector-ref bmeta 6)])))
         (cond
           [(and (vector? bmeta) (pair? raiders-now))
            (define thx (vector-ref bmeta 0))
            (define thy (vector-ref bmeta 1))
            (define mcx (vector-ref bmeta 2))
            (define mcy (vector-ref bmeta 3))
            (define local-ws (vector-ref bmeta 4))
            (define last-line-loss (and single-line? (vector-ref bmeta 7)))
            (define lone-air
              (and last-line-loss
                   (pair? (vector-ref bmeta 6)) (null? (cdr (vector-ref bmeta 6)))
                   (eq? (car (vector-ref bmeta 6)) (car raiders-now))
                   (memq (canon-unit-sym (car raiders-now)) '(oracle banshee))
                   (car raiders-now)))
            (define at-risk
              (filter (lambda (w)
                        (define wid (hash-ref w 'id 0))
                        (define cur-hp (rec-total-hp-sh w))
                        (or (hash-has-key? exposed wid)
                            (and last-line-loss (under-lethal-fire? w))
                            (and (not hit-only)
                                 (or (< cur-hp 20.0) ; pro-data: W58-P0-1D <20.0 HP critical pull
                                     (and (recently-hit? w) (wounded? w))))))
                      local-ws))
            (define spread? (and lone-air (pair? at-risk) (sustained-air-raid? lone-air at-risk)))
            (define rotating
              (cond
                [spread?
                 (include-exposed-gatherers local-ws at-risk lone-air (vector-ref bmeta 8))]
                [lone-air (focus-air-rotation tid last-line-loss lone-air at-risk)]
                [else at-risk]))
            (define wounded-set (for/seteqv ([w (in-list rotating)]) (hash-ref w 'id 0)))
            (for ([wid (in-list (hash-keys raid-evac-worker-ht))])
              (define wv (hash-ref raid-evac-worker-ht wid #f))
              (when (and (vector? wv) (= (vector-ref wv 0) tid) (not (set-member? wounded-set wid)))
                (hash-remove! raid-evac-worker-ht wid)
                (when (hash-has-key? workers-by-id wid) (hash-set! rel-def-ht wid frame))))
            (define walks (make-hasheq))
            (define can-walk?
              (and single-line? legal-mineral? (not (base-under-mine-quarantine? tid))
                   (null? active-nuke-pts)
                   (andmap (lambda (e) (melee-raider? (canon-unit-sym e))) raiders-now)))
            (define (walking? w)
              (define mp (and can-walk? (peel-patch w (vector-ref bmeta 8))))
              (when mp
                (define wid (hash-ref w 'id))
                (set-add! raid-evac-active-wset wid)
                (hash-remove! rel-def-ht wid)
                (reserve-evac-worker! wid tid)
                (unless (eq? mp 'continue)
                  (hash-update! walks mp (lambda (ids) (cons wid ids)) null)))
              mp)
            (define moving (filter-not walking? rotating))
            (for ([(mp tags) (in-hash walks)])
              (set! out-intents
                    (cons (make-mld-intent
                           #:source 'macro-scout #:priority 0
                           #:squad-or-group-id (string->symbol (format "raid-walk-~a" (hash-ref mp 'id)))
                           #:unit-tags tags #:ability-id 3666 #:target-kind 'unit
                           #:target-unit-tag (hash-ref mp 'id)
                           #:target-x (hash-ref mp 'x) #:target-y (hash-ref mp 'y))
                          out-intents)))
            (define-values (groups fork?)
              (cond [(null? moving) (values '() #f)]
                    [spread? (air-exit-groups lone-air moving)]
                    [else (values (list moving) #f)]))
            (define nr (exact->inexact (length raiders-now)))
            (define rcx (/ (for/sum ([e (in-list raiders-now)]) (safe-fl (hash-ref e 'x mcx) mcx)) nr))
            (define rcy (/ (for/sum ([e (in-list raiders-now)]) (safe-fl (hash-ref e 'y mcy) mcy)) nr))
            (define (route-rotation! wounded-ws index alternate?)
              (define flank (cond [(not fork?) 0] [(zero? index) 1] [else -1]))
              ;; A lone miner can step out of a melee without abandoning
              ;; the mineral line. Aim away from the nearest attacker, even
              ;; when the rest of the pack is on the other side of the hall.
              (define contact
                (and single-line? (null? (cdr wounded-ws))
                     (or alternate? (andmap (lambda (e) (melee-raider? (canon-unit-sym e))) raiders-now))
                     (let ([w (car wounded-ws)])
                       (define near
                         (fp-grid-nearest raid-enemy-grid (hash-ref w 'x) (hash-ref w 'y)
                                          melee-contact-radius #:include-bldgs? #f
                                          #:pred (lambda (ee)
                                                   (and (melee-raider? (fp-entry-sym ee))
                                                        (not (fp-entry-hallucination? ee))))))
                       ;; On a separate escape, prefer a short step away
                       ;; from the attacker over a distant shared shelter.
                       (define threat (or near (and alternate? (threat-in-reach w))))
                       (and threat (fp-entry-unit threat)))))
              (define dst-xy
                (pick-raid-evac-dest tid thx thy mcx mcy
                                     (if contact (hash-ref contact 'x) rcx)
                                     (if contact (hash-ref contact 'y) rcy)
                                     wounded-ws
                                     (or contact lone-air
                                         (and (set-member? rotate-only tid) (car raiders-now)))
                                     #:sustained? spread? #:flank flank))
              (define dx-tgt (car dst-xy))
              (define dy-tgt (cdr dst-xy))
              (define due-w '())
              (define blocked '())
              (for ([w (in-list wounded-ws)])
                (define wid (hash-ref w 'id 0))
                (set-add! raid-evac-active-wset wid)
                (hash-remove! rel-def-ht wid)
                (define prev-cf (reserve-evac-worker! wid tid))
                (define eff-cf (if (< frame prev-cf) -1000 prev-cf))
                (when (and (> (dist2d (safe-fl (hash-ref w 'x thx) thx)
                                      (safe-fl (hash-ref w 'y thy) thy)
                                      dx-tgt dy-tgt)
                              3.5)
                           (>= (- frame eff-cf) (SC2-SECONDS->FRAMES worker-retry-sec)))
                  (if (move-exposed? (hash-ref w 'x) (hash-ref w 'y)
                                     dx-tgt dy-tgt #:escaping? #t)
                      (set! blocked (cons w blocked))
                      (set! due-w (cons w due-w)))))
              (define on-vp-w
                (if vp-fix-raid?
                    (filter (lambda (w)
                              (in-viewport-box? free-camera? eff-cam-x eff-cam-y
                                                (safe-fl (hash-ref w 'x thx) thx)
                                                (safe-fl (hash-ref w 'y thy) thy)
                                                22.0 15.0))
                            due-w)
                    '()))
              ;; Keep the viewport requirement and ask for the same camera
              ;; attention as a group evacuation when a wounded miner is offscreen.
              (when (and (pair? due-w) (null? on-vp-w))
                (define focus (car due-w))
                (set! out-cam-bids
                      (cons (mld-camera-spec 'raid-evac
                                             (hash-ref focus 'x) (hash-ref focus 'y)
                                             1.24 #t 16)
                            out-cam-bids)))
              (when (pair? on-vp-w)
                (define wtags (map (lambda (w) (hash-ref w 'id 0)) on-vp-w))
                (for ([ewid (in-list wtags)])
                  (set! out-raid-commits (cons (vector ewid tid dx-tgt dy-tgt) out-raid-commits)))
                (set! out-intents
                      (cons (make-mld-intent
                             #:source 'macro-scout #:priority 0
                             ;; The selection batcher averages all point moves in a squad.
                             #:squad-or-group-id
                             (string->symbol
                              (cond [alternate? (format "raid-evac-~a-side-~a" tid index)]
                                    [fork? (format "raid-evac-~a-flank-~a" tid flank)]
                                    [spread? (format "raid-evac-~a-~a" tid (escape-side lone-air (car wounded-ws)))]
                                    [else (format "raid-evac-~a" tid)]))
                             #:unit-tags wtags #:ability-id 16 #:target-kind 'point
                             #:target-x dx-tgt #:target-y dy-tgt)
                            out-intents)))
              ;; A crossing can be clear from the group center and lethal
              ;; from one edge. Recompute once from the blocked miners,
              ;; keeping the original destination for the other workers.
              (when (and (not alternate?) (pair? blocked)
                         (< (length blocked) (length wounded-ws)))
                (route-rotation! (reverse blocked) index #t)))
            (for ([wounded-ws (in-list groups)] [index (in-naturals)])
              (route-rotation! wounded-ws index #f))]
           [else (release-raid-base-workers! tid)]))))

     ;; Resolve local escapes before dispatch. A worker can be outside
     ;; every surviving base and still have a pending return to mining.
     (define still-zoned-wids (mutable-seteqv))
     (define (dispatch-dodge! tid dx-d dy-d due-dodge-ws)
      (when (pair? due-dodge-ws)
        (define on-vp-dws
          (if vp-fix-raid?
              (filter (lambda (w)
                        (in-viewport-box? free-camera? eff-cam-x eff-cam-y
                                          (safe-fl (hash-ref w 'x dx-d) dx-d)
                                          (safe-fl (hash-ref w 'y dy-d) dy-d)
                                          22.0 15.0))
                      due-dodge-ws)
              '()))
        (define ndw (exact->inexact (length due-dodge-ws)))
        (define dwcx (/ (for/sum ([w (in-list due-dodge-ws)]) (safe-fl (hash-ref w 'x dx-d) dx-d)) ndw))
        (define dwcy (/ (for/sum ([w (in-list due-dodge-ws)]) (safe-fl (hash-ref w 'y dy-d) dy-d)) ndw))
        (cond
          [(pair? on-vp-dws)
           (define dtags (map (lambda (w) (hash-ref w 'id 0)) on-vp-dws))
           (for ([dwid (in-list dtags)])
             (set! out-effect-commits (cons (vector dwid tid dx-d dy-d) out-effect-commits)))
           (set! out-intents
                 (cons (make-mld-intent
                        #:source 'macro-scout #:priority 0
                        #:squad-or-group-id (string->symbol (format "effect-dodge-~a-~a-~a" tid dx-d dy-d))
                        #:unit-tags dtags #:ability-id 16 #:target-kind 'point
                        #:target-x dx-d #:target-y dy-d)
                       out-intents))]
          [else
           (set! out-cam-bids
                 (cons (mld-camera-spec 'raid-evac dwcx dwcy 1.24 #t 12)
                       out-cam-bids))])))
     (define (available? w)
       (define id (hash-ref w 'id 0))
       (and (> id 0) (not (set-member? claimed-builders id))
            (not (set-member? leased-def-set id))
            (not (set-member? proxy-wset-all id))
            (not (eqv? id active-scout-wid-now))
            (not (eqv? id pending-scout-wid))))
     (when (and allow-raid-evac?
                (or (pair? effects) (not (hash-empty? ret-wht)) (pair? enemy-units)
                    (positive? (fp-enemy-count step-fp 'high-templar))))
       (define proposed
         (for/hasheqv ([v (in-list out-raid-commits)])
           (values (vector-ref v 0) (cons (vector-ref v 2) (vector-ref v 3)))))
       (define (raid-pending? wid)
         (define prior (hash-ref raid-evac-worker-ht wid #f))
         (and prior (<= 0 (vector-ref prior 1) frame)
              ;; Keep the transfer check from reversing a departure that
              ;; already passed this frame's route check outside the line.
              ;; An uncommitted proposal never owns the observed order.
              (or (eq? prior (hash-ref departures wid #f))
                  (< (- frame (vector-ref prior 1)) (SC2-SECONDS->FRAMES worker-retry-sec)))))
       (define escapes (worker-escapes step-fp map-grids workers effects ret-wht available? proposed
                                       #:coordinate minimap-coordinate
                                       #:patches step-mps #:halls ready-gnd-ths
                                       #:raid-pending? raid-pending?))
       (unless (hash-empty? escapes)
         ;; A competing proposal can claim a tag even when no click is
         ;; admitted. Remove both that proposal and its pending commit.
         (define (keep? tag) (not (hash-has-key? escapes tag)))
         (set! out-intents
               (for/list ([order (in-list out-intents)]
                          #:do [(define ids (filter keep? (mld-intent-spec-unit-tags order)))]
                          #:when (pair? ids))
                 (struct-copy mld-intent-spec order [unit-tags ids])))
         (set! out-raid-commits
               (filter (lambda (v) (keep? (vector-ref v 0))) out-raid-commits))
         (define batches (make-hash))
         (for ([(wid pt) (in-hash escapes)])
           (set-add! still-zoned-wids wid)
           (set-add! raid-evac-active-wset wid)
           (hash-remove! rel-def-ht wid)
           (when pt
             (define prior (hash-ref effect-dodge-ht wid #f))
             (unless (and prior (evac-target? (car pt) (cdr pt) prior)
                          (< (- frame (vector-ref prior 1)) (SC2-SECONDS->FRAMES 0.71))) ; governor-param: interrupted dodge retry
               (hash-update! batches pt (lambda (ws) (cons (hash-ref workers-by-id wid) ws)) null))))
         (for ([(pt ws) (in-hash batches)])
           (dispatch-dodge! 0 (car pt) (cdr pt) ws))))

     ;; Stationary miners can also be gathering toward a covered patch.
     (when (pair? hostile-effect-circles)
        (for ([th (in-list ready-gnd-ths)]
              #:when (not (hash-has-key? raid-evac-state-ht (hash-ref th 'id 0))))
          (define tid (hash-ref th 'id 0))
          (define thx (safe-fl (hash-ref th 'x base-x) base-x))
          (define thy (safe-fl (hash-ref th 'y base-y) base-y))
          (define local-circles
            (filter (lambda (cv)
                      (<= (dist2d thx thy (vector-ref cv 0) (vector-ref cv 1)) 18.0)) ; physics: <=18.0t base + mineral line
                    hostile-effect-circles))
          (when (pair? local-circles)
            (define (pt-clear-of-circles? px py extra-buf)
              (for/and ([cv (in-list local-circles)])
                (>= (dist2d px py (vector-ref cv 0) (vector-ref cv 1))
                    (+ (vector-ref cv 2) extra-buf))))
            (define (min-circle-clearance px py)
              (for/fold ([mc 9999.0]) ([cv (in-list local-circles)])
                (min mc (- (dist2d px py (vector-ref cv 0) (vector-ref cv 1))
                           (vector-ref cv 2)))))
            ;; A gather issued before setup can carry a miner into a new zone.
            (define blocked-patches (mutable-seteqv))
            (define safe-base-mps
              (for/list ([mp (in-list step-mps)] #:when (hash? mp)
                         #:do [(define mx (safe-fl (hash-ref mp 'x 9999.0) 9999.0))
                               (define my (safe-fl (hash-ref mp 'y 9999.0) 9999.0))]
                         #:when (<= (dist2d thx thy mx my) 12.0) ; physics: local mineral line
                         #:do [(define blocked? (mineral-patch-in-hostile-effect-zone? mx my zoned-keepout-circles))
                               (when blocked? (set-add! blocked-patches (hash-ref mp 'id #f)))]
                         #:unless blocked?
                         #:when (pt-clear-of-circles? mx my 1.25)) ; physics: lateral pocket clearance
                mp))
            (define (gathering-into-danger? w)
              (define target (hash-ref w 'order-target-id #f))
              (and target (not (eqv? target 0))
                   (set-member? blocked-patches target)
                   (eq? (sc2-canonical-order-ability (hash-ref w 'order-ability-id 0)) 'harvest-gather)))
            (define nc (exact->inexact (length local-circles)))
            (define hcx (/ (for/sum ([cv (in-list local-circles)]) (vector-ref cv 0)) nc))
            (define hcy (/ (for/sum ([cv (in-list local-circles)]) (vector-ref cv 1)) nc))
            (define safe-mp-pocket-xy
              (and (pair? safe-base-mps)
                   (let* ([best-mp (argmax (lambda (mp)
                                             (min-circle-clearance (safe-fl (hash-ref mp 'x thx) thx)
                                                                   (safe-fl (hash-ref mp 'y thy) thy)))
                                           safe-base-mps)]
                          [smx (safe-fl (hash-ref best-mp 'x thx) thx)]
                          [smy (safe-fl (hash-ref best-mp 'y thy) thy)]
                          [cx (+ smx (* 0.25 (- thx smx)))]
                          [cy (+ smy (* 0.25 (- thy smy)))])
                     (and (pt-clear-of-circles? cx cy 1.15)
                          (cons cx cy)))))
            (define dodge-xy
              (or safe-mp-pocket-xy
                  (let ([away-ang
                         (if (> (dist2d thx thy hcx hcy) 0.25)
                             (atan (- thy hcy) (- thx hcx))
                             0.0)])
                    (or (for*/or ([r (in-list '(4.5 6.0 7.5 9.0))]
                                  [da (in-list '(0.0 0.55 -0.55 1.10 -1.10 1.65 -1.65 2.20 -2.20 3.14))])
                          (define px (+ thx (* r (cos (+ away-ang da)))))
                          (define py (+ thy (* r (sin (+ away-ang da)))))
                          (and (placement:placement-in-playable-bounds? px py)
                               (or (not map-grids) (placement:sc2-grid-pathable? map-grids px py #t))
                               (pt-clear-of-circles? px py 1.80)
                               (cons px py)))
                        (cons (+ thx (* 6.5 (cos away-ang)))
                              (+ thy (* 6.5 (sin away-ang))))))))
            (define dx-d (car dodge-xy))
            (define dy-d (cdr dodge-xy))
            (define zoned-ws
              (filter (lambda (w)
                        (define wid (hash-ref w 'id 0))
                        (and (available? w) (not (set-member? still-zoned-wids wid))
                             (let ([wx (safe-fl (hash-ref w 'x 9999.0) 9999.0)]
                                   [wy (safe-fl (hash-ref w 'y 9999.0) 9999.0)])
                               (and (<= (dist2d wx wy thx thy) 13.5)
                                    (or (gathering-into-danger? w)
                                        (for/or ([cv (in-list local-circles)])
                                          (<= (dist2d wx wy (vector-ref cv 0) (vector-ref cv 1))
                                              (vector-ref cv 3)))))))) ; physics: <=r+1.35t inside hostile effect danger ring
                      workers))
            (define due-dodge-ws '())
            (for ([w (in-list zoned-ws)])
              (define wid (hash-ref w 'id 0))
              (set-add! still-zoned-wids wid)
              (set-add! raid-evac-active-wset wid)
              (hash-remove! rel-def-ht wid)
              (define prev-dv (hash-ref effect-dodge-ht wid #f))
              (define prev-cf (if (and (vector? prev-dv) (= (vector-ref prev-dv 0) tid)) (vector-ref prev-dv 1) -1000))
              (define eff-cf (if (< frame prev-cf) -1000 prev-cf))
              (define w-ab (safe-int (hash-ref w 'order-ability-id 0) 0))
              (when (and (or (gathering-into-danger? w)
                             (> (dist2d (safe-fl (hash-ref w 'x thx) thx)
                                        (safe-fl (hash-ref w 'y thy) thy)
                                        dx-d dy-d)
                                1.8)) ; physics: >1.8t not yet arrived at safe lateral pocket
                         (or (>= (- frame eff-cf) (SC2-SECONDS->FRAMES 1.43)) ; governor-param: 32f (~1.43s) circle-dodge retry
                             (and (>= (- frame eff-cf) (SC2-SECONDS->FRAMES 0.71)) (not (= w-ab 16)))))
                (set! due-dodge-ws (cons w due-dodge-ws))))
            (dispatch-dodge! tid dx-d dy-d due-dodge-ws))))
     ;; Release only after both the order and the worker are safe.
     (for ([wid (in-list (hash-keys effect-dodge-ht))])
       (unless (set-member? still-zoned-wids wid)
         (hash-remove! effect-dodge-ht wid)
         (when (and (hash-has-key? workers-by-id wid)
                    (not (set-member? raid-evac-active-wset wid))
                    (not (hash-has-key? ret-wht wid))
                    (available? (hash-ref workers-by-id wid)))
           (hash-set! rel-def-ht wid frame)))))

  (mineral-line-defense-result
   raid-evac-active-wset
   cleared-raid-halls
   (list->seteqv quarantined-th-tags)
   (remove-duplicates quarantine-pts)
   zoned-keepout-circles
   out-intents
   out-cam-bids
   out-raid-commits
   stranded-lines
   out-effect-commits))
