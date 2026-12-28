#lang racket/base

;; =============================================================================
;; `lib/tactics/squad-abilities.rkt`
;; Unified Single-Pass Squad Ability, Mode, Transport & Detector Tether Engine
;;
;; Delegates pure targeting and hysteresis math to retained typed helpers
;; (`pro-spellcaster-micro.rkt`, `unit-mode-micro.rkt`, `disruptor-micro.rkt`,
;; `transport-drop-micro.rkt`, `overlord-vision-network.rkt`)
;; under one shared `spell-claims` + `order-ledger` lock for the focused squad.
;; =============================================================================

(require racket/flonum
         racket/list
         racket/math
         racket/set
         "../sc2-game-constants.rkt"
         "../perception/frame-perception.rkt"
         (only-in "../perception/caster-roles.rkt" fragile-flyer-type?)
         "../perception/worker-route.rkt"
         (only-in "../sc2-pathing.rkt" grid-cell-positive?)
         "tactics-types.rkt"
         (only-in "squad-registry.rkt" ling-at-damaged-building?)
         "order-ledger.rkt"
         "air-cover.rkt"
         "live-hazards.rkt"
         (only-in "combat-sim.rkt" bunker-manned? point-segment-dist-sq
                  lookup-sim-unit-profile sim-unit-profile-speed effective-weapon-range weapon-in-reach?)
         "depot-gate.rkt"
         (only-in "emergency-scan.rkt" spine-scan-point siege-sight-points)
         "concave-positioning.rkt"
         "pro-spellcaster-micro.rkt"
         "unit-mode-micro.rkt"
         "disruptor-micro.rkt"
         "transport-drop-micro.rkt"
         "overlord-vision-network.rkt"
         (only-in "zerg-burrow-micro.rkt"
                  make-burrow-dodge-tracker
                  execute-roach-tunneling-burrow-micro
                  execute-zerg-reactive-burrow-dodge-micro
                  execute-infestor-burrow-cast-micro)
         (only-in "mode-and-stealth-safety.rkt"
                  make-mode-stealth-state
                  plan-mobile-detector-cloak-and-home-escort
                  archon-merge-targetable-enemy-combat?
                  archon-merge-pair-safe?)
         (only-in "../plan/nydus.rkt"
                  plan-nydus-worm-tactics
                  plan-counter-nydus-worm-tactics))

(provide
 current-siege-requests settle-siege-requests! request-tank-mode!
 settle-transport-orders!
 STIMPACK-DURATION-FRAMES
 STIMPACK-MIN-HP-FRAC
 SIEGE-ENGAGE-MAX-RANGE
 LURKER-BURROW-BASE-RANGE
 LURKER-BURROW-UPGRADED-RANGE
 LURKER-UNBURROW-CLEARANCE
 SIEGE-LEAPFROG-OOR-MIN-FRAMES
 WIDOW-MINE-DWELL-MIN-FRAMES
 WIDOW-MINE-EMERGENCY-UNBURROW-HP-FRAC
 UNIT-MODE-MORPH-DWELL-MIN-FRAMES
 OVERLORD-VISION-CADENCE-FRAMES
 DETECTOR-ESCORT-REAR-TILES
 DETECTOR-STEALTH-STEP-TILES
 DETECTOR-STEALTH-FRONT-CLAMP-TILES
 DETECTOR-LEASH-DEADBAND-TILES
 RAVEN-STANDBY-REAR-TILES
 MEDIVAC-ESCORT-REAR-TILES
 FRAGILE-FLYER-AA-RETREAT-RADIUS
 KINEMATIC-WATCHDOG-TARGET-MIN-DIST
 KINEMATIC-WATCHDOG-MIN-PROGRESS-TILES
 KINEMATIC-WATCHDOG-STUCK-FRAMES
 KINEMATIC-WATCHDOG-BYPASS-MIN-TILES
 KINEMATIC-WATCHDOG-BYPASS-MAX-TILES
 (struct-out squad-ability-state)
 make-squad-ability-state
 reset-squad-ability-state!
 ensure-transport-tracker-synced!
 step-transport-safety!
 screen-transport-routes
 fragile-flyer-aa-retreat-target
 current-tactical-map-size
 squad-ability-overlord-scout-state
 squad-ability-kinematic-progress-ht
 squad-ability-camera-requests
 stalled-lurker-recall?
 active-ally-nova-camera-request
 unit-active-channel-or-approach-cast?
 compute-kinematic-bypass-point
 step-unit-kinematic-watchdog!
 point-in-budget-viewport?
 widow-mine-358f-dwell-ok?
 widow-mine-emergency-survival-unburrow?
 attach-unit-mode-sexps!
 step-squad-abilities!
 step-detector-support-tether!
 ;; W68-P0-3: CG 3 Pure-Caster Rear-Standoff & Raven Standoff Exports
 RAVEN-SPENT-REAR-TILES
 compute-squad-caster-rear-standoff-anchor)

;; -----------------------------------------------------------------------------
;; 1. Constants
;; -----------------------------------------------------------------------------

(define STIMPACK-DURATION-FRAMES 246)        ; physics: 11.0s LotV Stimpack buff duration (246 frames)
(define STIMPACK-MIN-HP-FRAC 0.45)           ; physics: >=45% HP floor prevents self-lethal Stim (10 HP Marine / 20 HP Marauder)
(define STIMPACK-MARINE-MIN-HP 20.0)         ; physics: >20 HP Marine floor leaves >10 HP post-Stim
(define STIMPACK-MARAUDER-MIN-HP 50.0)       ; physics: >50 HP Marauder floor leaves >30 HP post-Stim
(define STIMPACK-TRIGGER-RANGE 11.0)         ; physics: <=11.0t active enemy-combat engagement range for Bio Stimpack
(define STIMPACK-RETREAT-PURSUIT-RANGE 8.0)  ; physics: <=8.0t lethal pursuit range permitting Stimpack during retreat
(define STIMPACK-SQUAD-RECAST-CADENCE-FRAMES 120) ; pro-data: 120f (~5.4s) squad-level Stim re-cast cadence unless >=40% un-Stimmed
(define STIMPACK-UNSTIMMED-BYPASS-FRAC 0.40) ; governor-param: >=40% un-Stimmed active Bio cohort bypasses 120f cadence
(define SIEGE-ENGAGE-MAX-RANGE 15.5)         ; physics: 15.5t pre-contact siege anticipation range (13.0t weapon + 2.5t closing lead)
(define SIEGE-PRE-SIEGE-LINE-RANGE 16.5)     ; physics: 16.5t proactive pre-siege line range vs enemy Siege Tanks / Lurkers before entering 13.0t fire
(define SIEGE-ENGAGE-STATIC-MAX-RANGE 13.2)  ; physics: 13.2t standoff re-siege threshold vs stationary structures/non-closing
(define SIEGE-ENGAGE-MIN-RANGE 5.5)          ; physics: avoid sieging inside close melee surround
(define LURKER-BURROW-TALONS-RANGE 7.8)      ; physics: <= 8.0t fast-burrow Lurker range with Adaptive Talons
(define LURKER-BURROW-BASE-RANGE 9.2)        ; physics: 9.2t pre-Talons Lurker burrow lead covers 2.0s burrow channel
(define LURKER-BURROW-UPGRADED-RANGE 10.0)   ; physics: 10.0t Seismic Spines Lurker weapon range
(define LURKER-BURROW-ENGAGE-RANGE 10.0)     ; physics: upgraded Lurker spine range compatibility alias
(define SIEGE-MODE-DWELL-MIN-FRAMES 224)     ; physics: 10.0s minimum siege/burrow/AG dwell under steady threat
(define SIEGE-CONTACT-HOLD-DWELL-FRAMES 403) ; pro-data: 18.0s (403f) post-contact SiegeTank dwell before non-emergency unsiege
(define WIDOW-MINE-DWELL-MIN-FRAMES 358)     ; pro-data: 16.0s (358f) minimum burrowed Widow Mine dwell before non-reload unburrow
(define WIDOW-MINE-EMERGENCY-UNBURROW-HP-FRAC 0.25) ; physics: <25% HP reloading Widow Mine emergency survival unburrow threshold
(define WIDOW-MINE-THREAT-HOLD-RADIUS-TILES 18.0) ; physics: <=18.0t visible/remembered enemy combat locks loaded Widow Mine burrowed
(define WIDOW-MINE-UNBURROW-CLEAR-RADIUS-TILES 20.0) ; physics: >20.0t genuine enemy combat clearance before unburrowing loaded Widow Mine
(define WIDOW-MINE-RELOAD-CLEAR-RADIUS-TILES 12.0) ; physics: >12.0t enemy combat clearance before post-shot reload unburrow
(define SIEGE-REMEMBERED-ENEMY-TTL-FRAMES 336) ; physics: 15.0s (336f at 22.4 fps) OWM/memory enemy combat retention window
(define SIEGE-THREAT-HOLD-RADIUS-TILES 22.0) ; physics: <=22.0t visible/remembered enemy combat radius enforcing 403f siege dwell
(define SIEGE-REENTER-DWELL-MIN-FRAMES 36)   ; physics: 1.6s re-siege/re-burrow debounce after leapfrog step
(define SIEGE-LEAPFROG-OOR-MIN-FRAMES 72)    ; pro-data: 72f (3.2s) out-of-range dwell before rear staggered unsiege
(define SIEGE-FORWARD-UNSIEGE-SCREEN-RATIO 0.70) ; pro-data: >=0.70x live allied ground screen vs nearby enemy ground value required before forward Tank unsiege
(define SIEGE-FORWARD-UNSIEGE-SCREEN-RADIUS 14.0) ; physics: 14.0t allied ground-screen & immediate enemy ground scan radius around Tank line
(define SIEGE-FORWARD-UNSIEGE-ENEMY-HORIZON 24.0) ; physics: <24.0t enemy ground combat horizon triggering screen & <=40% staggered leapfrog cap
(define SIEGE-FORWARD-UNSIEGE-MIN-ENEMY-VAL 200.0) ; physics: >=200v (~4 supply) enemy ground force exceeds single covering Tank alpha-volley
(define SIEGE-LEAPFROG-MAX-UNSIEGE-FRAC 0.40) ; pro-data: <=40% simultaneous forward Tank unsiege cap (>=60% stay sieged covering advance)
(define SIEGE-LEAPFROG-MIN-COVER-FRAC 0.60) ; pro-data: >=60% of Siege Tank line stays sieged covering staggered leapfrog
(define APPROACH-CAST-GUARD-FRAMES 24)       ; pro-data: <= 24f (~1.07s) approach-cast order protection window
(define ROACH-BURROW-HP-FRAC 0.38)           ; physics: burrow injured Roach below 38% HP with Tunneling Claws
(define ROACH-UNBURROW-HP-FRAC 0.80)         ; physics: unburrow regenerated Roach at >= 80% HP
(define READY-WEAPON-PICKUP-MIN-CD 4.0)      ; physics: >= 4f cooldown required for non-emergency backswing pickup
(define EMERGENCY-SAVE-EHP-FRAC 0.45)        ; physics: <= 45% EHP qualifies as emergency life-saving rescue
;; Live SC2 supplies dimensions relative to the cropped playable origin.
(define current-tactical-map-size
  (make-parameter (cons SC2-DEFAULT-MAP-WIDTH SC2-DEFAULT-MAP-HEIGHT)))

(define OVERLORD-VISION-CADENCE-FRAMES 90)   ; governor-param: 4.0s coarse Overlord pillar check cadence
(define DETECTOR-ESCORT-REAR-TILES 2.5)      ; physics: safe rear tether distance behind parent squad
(define OBSERVER-ESCORT-REAR-TILES 4.0)      ; physics: 4.0t (3.0..5.0t band) Observer rear escort standoff (11.0t detector covers front)
(define OBSERVER-ESCORT-AA-REAR-TILES 4.5)   ; physics: 4.5t deeper rear standoff behind centroid when enemy AA is within 18.0t
(define OBSERVER-AA-THREAT-SYMS
  '(viking-fighter viking cyclone missile-turret widow-mine widow-mine-burrowed))
(define DETECTOR-STEALTH-STEP-TILES 8.5)     ; physics: stand 8.5t from stealth enemy (inside 11t sight)
(define DETECTOR-STEALTH-FRONT-CLAMP-TILES 0.5) ; physics: max +0.5t detector lead ahead of front allies
(define DETECTOR-LEASH-DEADBAND-TILES 3.0)   ; physics: 3.0t arrival deadband eliminates <2.5t detector leash jitter
(define RAVEN-STANDBY-REAR-TILES 4.0)        ; physics: hold ready Raven 4.0t (3.5..5.0t band) behind frontline centroid
(define RAVEN-SPENT-REAR-TILES 5.0)          ; physics: hold cast-spent (<50e/<75e) or non-commit Raven 5.0t behind centroid
(define MEDIVAC-ESCORT-REAR-TILES 3.0)       ; physics: tether escort Medivac 3.0t behind front ground cluster
(define FRAGILE-FLYER-AA-RETREAT-RADIUS 11.0) ; physics: <=11.0t enemy AA retreat trigger for detectors/casters
(define FRAGILE-FLYER-ESCAPE-STEP-TILES 12.0) ; physics: 12.0t retreat step away from <=11.0t enemy AA or HP loss
(define OFFSCREEN-MINIMAP-GRID 3.0)          ; pro-data: 3.0t coarse minimap click quantization
(define OFFSCREEN-DETECTOR-CD-FRAMES 20)     ; pro-data: 20f (0.89s) off-screen minimap command cadence
(define KINEMATIC-WATCHDOG-TARGET-MIN-DIST 4.5) ; physics: >4.5t remaining distance to order target
(define KINEMATIC-WATCHDOG-MIN-PROGRESS-TILES 1.75) ; physics: <1.75t displacement marks wedged unit
(define KINEMATIC-WATCHDOG-STUCK-FRAMES 90)  ; physics: 90 game loops (4.02s Faster) stuck threshold
(define KINEMATIC-WATCHDOG-BYPASS-MIN-TILES 4.5) ; physics: inner bypass ray projection radius
(define KINEMATIC-WATCHDOG-BYPASS-MAX-TILES 7.5) ; physics: outer bypass ray projection radius
(define KINEMATIC-BYPASS-HOLD-FRAMES 32)     ; physics: 1.43s bypass walk window before resuming direct pathing
(define UNIT-MODE-MORPH-DWELL-MIN-FRAMES 112) ; pro-data: 112f (5.0s) Hellion/Viking/Thor morph hysteresis

;; -----------------------------------------------------------------------------
;; 2. Instance-Scoped Ability State
;; -----------------------------------------------------------------------------

(struct squad-ability-state
  (claims
   mode-tracker
   disruptor-tracker
   transport-tracker
   leapfrog-ht
   stim-until-ht
   mode-last-frame-ht
   mode-switch-last-frame-ht
   adept-shade-birth-ht
   latest-ally-nova-cast
   overlord-last-frame
   detector-last-offscreen-frame
   detector-last-x
   detector-last-y)
  #:mutable
  #:transparent)

(define (make-squad-ability-state)
  (squad-ability-state
   (make-spell-claims)
   (make-unit-mode-tracker)
   (make-disruptor-tactical-tracker)
   (make-transport-tracker)
   (make-hasheq)
   (make-hasheqv)
   (make-hash)
   (make-hash)
   (make-hasheqv)
   #f
   -9999
   -9999
   -999.0
   -999.0))

(define (reset-squad-ability-state! st)
  (set-squad-ability-state-claims! st (make-spell-claims))
  (set-squad-ability-state-mode-tracker! st (make-unit-mode-tracker))
  (set-squad-ability-state-disruptor-tracker! st (make-disruptor-tactical-tracker))
  (set-squad-ability-state-transport-tracker! st (make-transport-tracker))
  (hash-clear! (squad-ability-state-leapfrog-ht st))
  (hash-clear! (squad-ability-state-stim-until-ht st))
  (hash-clear! (squad-ability-state-mode-last-frame-ht st))
  (hash-clear! (squad-ability-state-mode-switch-last-frame-ht st))
  (hash-clear! (squad-ability-state-adept-shade-birth-ht st))
  (set-squad-ability-state-latest-ally-nova-cast! st #f)
  (set-squad-ability-state-overlord-last-frame! st -9999)
  (set-squad-ability-state-detector-last-offscreen-frame! st -9999)
  (set-squad-ability-state-detector-last-x! st -999.0)
  (set-squad-ability-state-detector-last-y! st -999.0))

(define (squad-ability-overlord-scout-state st)
  (hash-ref! (squad-ability-state-leapfrog-ht st) 'overlord-scout-state make-hasheq))

(define (squad-ability-kinematic-progress-ht st)
  (hash-ref! (squad-ability-state-leapfrog-ht st) 'kinematic-progress-ht make-hasheqv))

(define (squad-ability-mode-stealth-state st)
  (hash-ref! (squad-ability-state-leapfrog-ht st) 'mode-stealth-state make-mode-stealth-state))

(define (squad-ability-burrow-dodge-tracker st)
  (hash-ref! (squad-ability-state-leapfrog-ht st) 'burrow-dodge-tracker make-burrow-dodge-tracker))

;; -----------------------------------------------------------------------------
;; 3. Viewport & Unit Inspection Helpers
;; -----------------------------------------------------------------------------

(define (to-fl v fallback)
  (cond
    [(flonum? v) (if (or (nan? v) (infinite? v)) fallback v)]
    [(real? v)
     (define f (exact->inexact v))
     (if (or (nan? f) (infinite? f)) fallback f)]
    [else fallback]))

(define (dist2d x1 y1 x2 y2)
  (define dx (fl- x1 x2))
  (define dy (fl- y1 y2))
  (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))

(define (quantize-minimap v)
  (fl* OFFSCREEN-MINIMAP-GRID (flround (fl/ v OFFSCREEN-MINIMAP-GRID))))

(define (point-in-budget-viewport? budget x y)
  (define cx (to-fl (fairplay-tactical-budget-cam-x budget) 32.0))
  (define cy (to-fl (fairplay-tactical-budget-cam-y budget) 32.0))
  (define hw (fl* 0.5 (fairplay-tactical-budget-viewport-w budget)))
  (define hh (fl* 0.5 (fairplay-tactical-budget-viewport-h budget)))
  (define fx (to-fl x cx))
  (define fy (to-fl y cy))
  (and (fl>= fx (fl- cx hw))
       (fl<= fx (fl+ cx hw))
       (fl>= fy (fl- cy hh))
       (fl<= fy (fl+ cy hh))))

;; Unit clicks need an extra inset on a physical screen.
(define (unit-click-in-view? budget x y [hw 11.2] [hh 7.2]) ; physics: inset within a 24x16 playable view
  (or (global-tactical-budget? budget)
      (and (point-in-budget-viewport? budget x y)
           (fl<= (flabs (fl- x (fairplay-tactical-budget-cam-x budget))) hw)
           (fl<= (flabs (fl- y (fairplay-tactical-budget-cam-y budget))) hh))))

;; Clip the caster's escape segment to the screen. A step measured from
;; the camera center can send a caster at the edge back into weapon range.
(define (viewport-escape-point budget ux uy tx ty)
  (define (fraction u target center size)
    (define delta (fl- target u))
    (define half (fl* 0.5 size))
    (cond [(fl> delta 0.0) (fl/ (fl- (fl+ center half) u) delta)]
          [(fl< delta 0.0) (fl/ (fl- (fl- center half) u) delta)]
          [else 1.0]))
  (define f
    (flmax 0.0
           (flmin 1.0
                  (fraction ux tx (fairplay-tactical-budget-cam-x budget)
                            (fairplay-tactical-budget-viewport-w budget))
                  (fraction uy ty (fairplay-tactical-budget-cam-y budget)
                            (fairplay-tactical-budget-viewport-h budget)))))
  ;; At the exact edge leave the target outside. The viewport check
  ;; then declines a zero-length click that would stop an escape.
  (if (fl> f 0.0)
      (values (fl+ ux (fl* f (fl- tx ux))) (fl+ uy (fl* f (fl- ty uy))))
      (values tx ty)))

(define (uh-tag u)
  (if (hash? u)
      (let ([id (or (hash-ref u 'id #f) (hash-ref u 'tag 0))])
        (if (exact-integer? id) id 0))
      0))

(define (uh-sym u)
  (if (hash? u)
      (let ([t (or (hash-ref u 'type #f) (hash-ref u 'unit-type 'unknown))])
        (if (symbol? t) t 'unknown))
      'unknown))

(define (uh-xy u dx dy)
  (if (hash? u)
      (values (to-fl (hash-ref u 'x dx) dx) (to-fl (hash-ref u 'y dy) dy))
      (values dx dy)))

(define (zerg-unit-burrowed? u burrowed-type)
  (and (hash? u)
       (let ([utype (uh-sym u)])
         (not (not (or (eq? utype burrowed-type)
                       (and (symbol? utype)
                            (regexp-match? #rx"-burrowed$" (symbol->string utype)))
                       (hash-ref u 'burrowed #f)
                       (hash-ref u 'is-burrowed #f)
                       (hash-ref u 'is-burrowed? #f)))))))

(define (squad-ability-camera-requests st)
  (if (squad-ability-state? st)
      (hash-ref (squad-ability-state-mode-last-frame-ht st) 'step-camera-requests '())
      '()))

(define (active-ally-nova-camera-request fp [st #f])
  (cond
    [(or (not (frame-perception? fp))
         (let ([r (frame-perception-race fp)])
           (and (memq r '(Zerg Terran)) #t))) ; sc2-constant: only Protoss Disruptors emit Purification Novas
     #f]
    [else
     (define frame (frame-perception-frame fp))
     (define ag (frame-perception-ally-all-grid fp))
     (define av (spatial-grid-entries ag))
     (define live-xy
       (for/or ([i (in-range (spatial-grid-count ag))])
         (define ae (vector-ref av i))
         (define asym (fp-entry-sym ae))
         (cond
           [(fp-entry-bldg? ae) #f]
           [(eq? asym 'disruptor-phased)
            (cons (fp-entry-x ae) (fp-entry-y ae))]
           [(eq? asym 'disruptor)
            (define nu (fp-entry-unit ae))
            (and (hash? nu)
                 (equal? (hash-ref nu 'order-ability-id 0) 2346) ; physics: SC2 2346 Purification Nova order
                 (cons (fp-entry-x ae) (fp-entry-y ae)))]
           [(memq asym '(unknown unit other))
            (define nu (fp-entry-unit ae))
            (define utid (and (hash? nu) (or (hash-ref nu 'unit_type #f) (hash-ref nu 'unit-type 0))))
            (and (equal? utid 733) ; physics: SC2 733 DisruptorPhased
                 (cons (fp-entry-x ae) (fp-entry-y ae)))]
           [else #f])))
     (define cast-rec
       (and (squad-ability-state? st)
            (or (squad-ability-state-latest-ally-nova-cast st)
                (hash-ref (squad-ability-state-mode-last-frame-ht st) 'last-nova-cast-rec #f))))
     (when (and (squad-ability-state? st) (vector? cast-rec) (< frame (vector-ref cast-rec 0)))
       (set-squad-ability-state-latest-ally-nova-cast! st #f)
       (hash-remove! (squad-ability-state-mode-last-frame-ht st) 'last-nova-cast-rec))
     (cond
       [live-xy
        (camera-salience-request 'nova-ball (car live-xy) (cdr live-xy) 0.99 #t 50)] ; physics: 50f Nova flight lock
       [(and (vector? cast-rec) (<= 0 (- frame (vector-ref cast-rec 0)) 50)) ; physics: 50f window from 2346 cast
        (camera-salience-request 'nova-ball (vector-ref cast-rec 1) (vector-ref cast-rec 2) 0.99 #t 50)]
       [else #f])]))

(define (enemy-combat-or-sdef-val-near fp x y radius)
  (define eg (frame-perception-enemy-all-grid fp))
  (define sdef-cnt 0)
  (define val-sum 0.0)
  (for ([ee (in-list (fp-grid-query-radius eg x y radius))])
    (define esym (fp-entry-sym ee))
    (cond
      [(and (fp-entry-bldg? ee)
            (memq esym '(photon-cannon bunker planetary-fortress spine-crawler)))
       (when (and (fl>= (uh-progress (fp-entry-unit ee)) SC2-BUILD-COMPLETE-PROGRESS)
                  (or (not (eq? esym 'bunker)) (bunker-manned? ee #t)))
         (set! sdef-cnt (+ sdef-cnt 1)))
       (set! val-sum (fl+ val-sum (flmax 150.0 (fp-entry-val ee))))] ; physics: static defense threat value
      [(and (fp-entry-combat? ee)
            (not (memq esym '(phoenix corruptor viking-fighter))))
       (set! val-sum (fl+ val-sum (flmax 25.0 (fp-entry-val ee))))]))
  (values val-sum sdef-cnt))

(define (ally-combat-val-near fp x y radius)
  (for/fold ([s 0.0])
            ([ae (in-list (fp-grid-query-radius (frame-perception-ally-all-grid fp) x y radius))])
    (if (fp-entry-combat? ae)
        (fl+ s (flmax 25.0 (fp-entry-val ae)))
        s)))

(define (sync-live-adept-shades! fp mode-ht shade-birth-ht frame)
  (cond
    [(and (frame-perception? fp)
          (memq (frame-perception-race fp) '(Zerg Terran))) ; sc2-constant: Adept Shades are Protoss-only
     '()]
    [else
     (define ag (frame-perception-ally-all-grid fp))
     (define av (spatial-grid-entries ag))
     (define live-seen (make-hasheqv))
     (define shades
       (for/fold ([acc '()]) ([i (in-range (spatial-grid-count ag))])
         (define ae (vector-ref av i))
         (define asym (fp-entry-sym ae))
         (cond
           [(fp-entry-bldg? ae) acc]
           [(and (> (fp-entry-tag ae) 0)
                 (or (eq? asym 'adept-phase-shift)
                     (and (memq asym '(unknown unit other))
                          (let ([su (fp-entry-unit ae)])
                            (and (hash? su)
                                 (equal? (or (hash-ref su 'unit_type #f) (hash-ref su 'unit-type 0)) 801)))))) ; physics: SC2 801 AdeptPhaseShift
            (define su (fp-entry-unit ae))
            (if (hash? su)
                (let* ([stag (fp-entry-tag ae)]
                       [bf (cond
                             [(real? (hash-ref su 'birth-frame #f))
                              (inexact->exact (round (hash-ref su 'birth-frame frame)))]
                             [(real? (hash-ref su 'shade-age #f))
                              (- frame (inexact->exact (round (hash-ref su 'shade-age 0))))]
                             [else
                              (define prev (and (hash? shade-birth-ht) (hash-ref shade-birth-ht stag #f)))
                              (if (and prev (<= prev frame) (< (- frame prev) 165)) ; physics: 160f shade lifetime + 5f margin
                                  prev
                                  (let ([cf (hash-ref mode-ht 'last-adept-shade-cast-frame -9999)])
                                    (if (and (>= cf 0) (<= cf frame) (< (- frame cf) 160)) cf frame)))])])
                  (hash-set! live-seen stag #t)
                  (when (hash? shade-birth-ht)
                    (hash-set! shade-birth-ht stag bf))
                  (cons (vector stag (fp-entry-x ae) (fp-entry-y ae) bf su) acc))
                acc)]
           [else acc])))
     (when (hash? shade-birth-ht)
       (for ([k (in-list (hash-keys shade-birth-ht))])
         (unless (hash-has-key? live-seen k)
           (hash-remove! shade-birth-ht k))))
     (reverse shades)]))

(define (shade-raider? e)
  (define sym (fp-entry-sym e))
  (and (fp-entry-combat? e) (not (fp-entry-air? e)) (not (fp-entry-bldg? e))
       (not (fp-entry-hallucination? e))
       (enemy-hash-live-visible? (fp-entry-unit e))
       (not (eqv? (hash-ref (fp-entry-unit e) 'cloak 0) 1))
       (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE sym)
       (sc2-unit-can-attack-ground? sym)))

;; A pursuit cast can outlive the raid's approach. Keep the firing line
;; only if all casters have shots and none of the shades would have one.
(define (defensive-shade-loses-contact? fp adepts shades)
  (define (in-contact? x y)
    (fp-grid-ormap-within
     (frame-perception-enemy-all-grid fp) x y
     8.5 ; physics: Adept reach plus both collision radii
     (lambda (e d2)
       (and (shade-raider? e)
            (ground-weapon-reaches? 'adept (fp-entry-sym e) d2)))))
  (and (for/and ([u (in-list adepts)])
         (define-values (x y) (uh-xy u 0.0 0.0))
         (in-contact? x y))
       (not (for/or ([sv (in-list shades)])
              (in-contact? (vector-ref sv 1) (vector-ref sv 2))))))

(define (check-terminal-adept-shade-cancel! fp mode-ht squad-view budget frame live-shades acted-tags emit-batch! owner-sid-for
                                          home-x home-y parent-tags viewport-available?)
  (define term-shades
    (filter (lambda (sv)
              (define age (- frame (vector-ref sv 3)))
              (and (>= age 116) (<= age 152))) ; physics: 116..152f terminal window before 160f teleport
            live-shades))
  (define mode (hash-ref mode-ht 'last-adept-shade-mode 'harass))
  (define cancel-key (cons 'last-adept-shade-cancel-frame (squad-view-id squad-view)))
  (cond
    [(or (null? term-shades)
         (eq? mode 'escape)
         (<= (- frame (hash-ref mode-ht cancel-key -9999)) 40)) ; pro-data: 40f per-squad cancel debounce
     #f]
    [else
     (define squad-adepts
       (for/fold ([acc '()]) ([t (in-list parent-tags)])
         (define u (fp-ally-unit-by-tag fp t))
         (if (and u (eq? (uh-sym u) 'adept) (not (hash-has-key? acted-tags t)))
             (cons u acc)
             acc)))
     (define (cancel!)
       (define tags (reverse (map uh-tag squad-adepts)))
       (define use-vp?
         (and viewport-available? (fairplay-tactical-budget-camera-fixated? budget)
              (for/and ([u (in-list squad-adepts)])
                (define-values (x y) (uh-xy u home-x home-y))
                (point-in-budget-viewport? budget x y))))
       ;; A rejected request must not suppress retries during the remaining window.
       (and (emit-batch!
             (tactical-command-batch (owner-sid-for (car tags))
                                     (if use-vp? 'viewport-type-click 'control-group)
                                     use-vp?
                                     'batch-ability-no-target 'cancel-adept-phase-shift
                                     tags 0 #f #f #f))
            (begin (hash-set! mode-ht cancel-key frame) #t)))
     (cond
       [(null? squad-adepts) #f]
       [(eq? mode 'defend)
        (and (not (eq? (squad-view-state squad-view) 'retreat))
             (defensive-shade-loses-contact? fp squad-adepts term-shades)
             (cancel!))]
       [else
        (define fn-s (exact->inexact (length term-shades)))
        (define shx (fl/ (for/fold ([s 0.0]) ([v (in-list term-shades)]) (fl+ s (vector-ref v 1))) fn-s))
        (define shy (fl/ (for/fold ([s 0.0]) ([v (in-list term-shades)]) (fl+ s (vector-ref v 2))) fn-s))
        (define-values (e-val-sh0 sdef-sh) (enemy-combat-or-sdef-val-near fp shx shy 10.5)) ; physics: 10.5t shade danger scan
        ;; W61: Include 13.0t out-ranging Sieged Tanks within 13.5t of shade landing zone so Adepts
        ;; never teleport directly into overlapping Tank splash just outside the 10.5t scan ring.
        (define e-tank-val-sh
          (for/fold ([tv 0.0])
                    ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) shx shy 13.5))]) ; physics: 13.5t Sieged Tank splash scan
            (if (and (eq? (fp-entry-sym ee) 'siege-tank-sieged)
                     (fl> (dist2d shx shy (fp-entry-x ee) (fp-entry-y ee)) 10.5)) ; physics: avoid double-counting <=10.5t Tanks
                (fl+ tv 275.0) ; sc2-constant: 150M+125G Siege Tank value
                tv)))
        (define e-val-sh (fl+ e-val-sh0 e-tank-val-sh))
        (define pack-val (fl* 125.0 (exact->inexact (length squad-adepts)))) ; physics: 125 resource cost per Adept
        (define fn-a (exact->inexact (length squad-adepts)))
        (define acx (fl/ (for/fold ([s 0.0]) ([u (in-list squad-adepts)])
                           (let-values ([(ux _uy) (uh-xy u shx shy)]) (fl+ s ux))) fn-a))
        (define acy (fl/ (for/fold ([s 0.0]) ([u (in-list squad-adepts)])
                           (let-values ([(_ux uy) (uh-xy u shx shy)]) (fl+ s uy))) fn-a))
        (define-values (e-val-par _sdef-par) (enemy-combat-or-sdef-val-near fp acx acy 8.5)) ; physics: 8.5t surround scan
        (define a-val-par (ally-combat-val-near fp acx acy 10.5))
        (define lethal-parent-surround?
          (and (fl> e-val-par 0.0) (fl< a-val-par (fl* 0.50 e-val-par)))) ; governor-param: <0.50x lethal surround
        ;; A forward shade can be steered back after the squad disengages.
        ;; Check its actual landing point before cancelling the return.
        (define safer-return?
          (and (fl< (dist2d shx shy home-x home-y) (dist2d acx acy home-x home-y))
               (zero? sdef-sh)
               (or (fl= e-val-sh 0.0) (fl< e-val-sh e-val-par))))
        (and (not lethal-parent-surround?)
             (or (fl> e-val-sh (fl* 1.10 pack-val))
                 (>= sdef-sh 2)
                 (and (eq? (squad-view-state squad-view) 'retreat)
                      (not safer-return?)))
             (cancel!))])]))

(define (uh-hp-frac u)
  (if (not (hash? u))
      1.0
      (let* ([hp (to-fl (or (hash-ref u 'hp #f) (hash-ref u 'health 45.0)) 45.0)]
             [mhp (flmax 1.0 (to-fl (or (hash-ref u 'max-hp #f) (hash-ref u 'health-max hp)) hp))])
        (fl/ hp mhp))))

(define (uh-progress u)
  (if (hash? u)
      (to-fl (or (hash-ref u 'build-progress #f) (hash-ref u 'progress 1.0)) 1.0)
      1.0))

;; Normalizes SC2 weapon cooldown to frames (`sc2-observation->runtime-obs-hash` sets `'hull-hp` and stores seconds)
(define (uh-weapon-cd-frames u)
  (cond
    [(not (hash? u)) 0.0]
    [(real? (hash-ref u 'weapon-cooldown-frames #f))
     (to-fl (hash-ref u 'weapon-cooldown-frames 0.0) 0.0)]
    [else
     (define raw (to-fl (or (hash-ref u 'weapon-cooldown #f)
                            (hash-ref u 'weapon_cooldown 0.0))
                        0.0))
     (if (or (hash-has-key? u 'hull-hp)
             (and (fl> raw 0.0) (fl< raw 1.9) (not (integer? raw)))) ; physics: convert seconds -> Faster frames (22.4 fps)
         (fl* raw SC2-FASTER-FPS)
         raw)]))

(define (uh-stim-hp-ok? u sym)
  (if (not (hash? u))
      #f
      (let ([raw-hp (or (hash-ref u 'hp #f) (hash-ref u 'health #f))])
        (if (real? raw-hp)
            (let ([hp (to-fl raw-hp 0.0)]
                  [min-abs (if (eq? sym 'marauder) STIMPACK-MARAUDER-MIN-HP STIMPACK-MARINE-MIN-HP)])
              (and (fl>= (uh-hp-frac u) STIMPACK-MIN-HP-FRAC)
                   (fl> hp min-abs)))
            #t))))

(define (real-enemy-combat-fp-entry? ee)
  (and (not (fp-entry-bldg? ee))
       (fp-entry-combat? ee)
       (not (memq (fp-entry-sym ee)
                  '(scv probe drone drone-burrowed mule larva egg
                    overlord overlord-transport observer observer-siege-mode
                    overseer overseer-siege-mode changeling changeling-zealot
                    changeling-zergling changeling-zergling-wings
                    changeling-marine changeling-marine-shield)))
       (let ([uh (fp-entry-unit ee)])
         (not (and (hash? uh)
                   (or (eq? (hash-ref uh 'hallucination? (hash-ref uh 'is-hallucination #f)) #t)
                       (eq? (hash-ref uh 'snapshot? #f) #t)
                       (eqv? (hash-ref uh 'display-type 1) 2))))))) ; physics: 2 = fog snapshot

(define ACTIVE-CHANNEL-ORDER-ABILITY-IDS
  ;; 173 Graviton Beam, 249 Neural Parasite, 290/2069/2073 Viper Consume, 401 Yamato Cannon,
  ;; 1766 Archon Warp, 2324 Cyclone Lock-On, 2358 Tactical Jump, 2714 Steady Targeting
  '(173 249 290 401 1766 2069 2073 2324 2358 2714))

(define (zerg-structure-default-max-hp sym fallback)
  (case sym
    [(hatchery) 1500.0] ; sc2-constant: LotV Zerg structure max HP
    [(lair) 1800.0]
    [(hive) 2500.0]
    [(spawning-pool greater-spire) 1000.0]
    [(roach-warren baneling-nest hydralisk-den infestation-pit lurker-den lurker-den-mp spire ultralisk-cavern nydus-network) 850.0]
    [(evolution-chamber) 750.0]
    [(extractor extractor-rich) 500.0]
    [else (flmax 1.0 fallback)]))

(define (zerg-healthy-consume-bldg-score bh)
  (cond
    [(not (hash? bh)) 0.0]
    [else
     (define sym (uh-sym bh))
     (define prog (to-fl (hash-ref bh 'build-progress (hash-ref bh 'progress 1.0)) 1.0))
     (define hp (to-fl (or (hash-ref bh 'hp #f) (hash-ref bh 'health 0.0)) 0.0))
     (define raw-max (flmax (to-fl (hash-ref bh 'max-hp 0.0) 0.0)
                            (flmax (to-fl (hash-ref bh 'max-health 0.0) 0.0)
                                   (to-fl (hash-ref bh 'health-max 0.0) 0.0))))
     (define mhp (if (fl> raw-max 0.0) (flmax raw-max hp) (zerg-structure-default-max-hp sym hp)))
     (cond
       [(or (fl< prog 0.999)
            (fl< hp 400.0) ; physics: >=400.0 HP healthy Zerg Consume floor
            (fl< (fl/ hp (flmax 1.0 mhp)) 0.60)) ; governor-param: >=0.60 HP ratio prevents starving structures
        0.0]
       [(memq sym '(hatchery lair hive evolution-chamber extractor extractor-rich spawning-pool roach-warren))
        (fl+ 135.0 (fl* 0.04 hp))]
       [(memq sym '(baneling-nest hydralisk-den infestation-pit lurker-den lurker-den-mp
                    spire greater-spire ultralisk-cavern nydus-network))
        (fl+ 75.0 (fl* 0.03 hp))]
       [else 0.0])]))

(define (zerg-healthy-consume-bldg-max-casters bh)
  (define sym (uh-sym bh))
  (define hp (to-fl (or (hash-ref bh 'hp #f) (hash-ref bh 'health 0.0)) 0.0))
  (define raw-max (flmax (to-fl (hash-ref bh 'max-hp 0.0) 0.0)
                         (flmax (to-fl (hash-ref bh 'max-health 0.0) 0.0)
                                (to-fl (hash-ref bh 'health-max 0.0) 0.0))))
  (define mhp (if (fl> raw-max 0.0) (flmax raw-max hp) (zerg-structure-default-max-hp sym hp)))
  (define safe-floor (flmax 400.0 (fl* 0.60 mhp)))
  (max 1 (+ 1 (max 0 (exact-floor (fl/ (flmax 0.0 (fl- hp safe-floor)) 200.0)))))) ; physics: 200.0 HP max drain per Viper Consume

(define APPROACH-CAST-ORDER-ABILITY-IDS
  ;; 74 Fungal, 140 Feedback, 1036 Psi Storm, 1526 Force Field, 1628 EMP,
  ;; 1664 Transfuse, 2063 Blinding Cloud, 2067 Abduct, 2338 Corrosive Bile,
  ;; 2346 Purification Nova, 2542 Parasitic Bomb, 3747 Interference Matrix, 3753 Anti-Armor Missile
  '(74 140 1036 1526 1628 1664 2063 2067 2338 2346 2542 3747 3753))

(define (extract-unit-order-ability-ids u)
  (if (not (hash? u))
      '()
      (let* ([top-id (hash-ref u 'order-ability-id #f)]
             [ords (hash-ref u 'orders '())]
             [from-ords
              (if (list? ords)
                  (for/fold ([acc '()]) ([o (in-list ords)])
                    (cond
                      [(exact-positive-integer? o) (cons o acc)]
                      [(hash? o)
                       (define aid (or (hash-ref o 'ability-id #f)
                                       (hash-ref o 'ability_id #f)))
                       (if (exact-positive-integer? aid) (cons aid acc) acc)]
                      [else acc]))
                  '())])
        (if (exact-positive-integer? top-id)
            (cons top-id from-ords)
            from-ords))))

;; Protects active channeled abilities AND recent (<= 24f) approach-cast spell orders
;; so approaching Ghosts/Vipers/Ravens/HTs/Infestors are not yanked back before casting!
(define (unit-active-channel-or-approach-cast? u oledger mode-ht frame)
  (cond
    [(not (hash? u)) #f]
    [else
     (define tag (uh-tag u))
     (define aids (extract-unit-order-ability-ids u))
     (define active-chan?
       (for/or ([aid (in-list aids)])
         (not (not (memv aid ACTIVE-CHANNEL-ORDER-ABILITY-IDS)))))
     (cond
       [active-chan? #t]
       [else
        (define approach-aid
          (for/or ([aid (in-list aids)])
            (and (memv aid APPROACH-CAST-ORDER-ABILITY-IDS) aid)))
        (cond
          [approach-aid
           (define trk
             (and (> tag 0)
                  (in-progress-order-ledger? oledger)
                  (order-ledger-unit-active-order oledger tag)))
           (define ledger-f
             (and (tracked-order? trk)
                  (eq? (tracked-order-kind trk) 'cast-spell)
                  (tracked-order-issued-frame trk)))
           (define key (cons tag 'approach-cast-start))
           (define rec (and (> tag 0) (hash? mode-ht) (hash-ref mode-ht key #f)))
           (define start-f
             (cond
               [(and (pair? rec) (= (car rec) approach-aid)) (cdr rec)]
               [(exact-integer? ledger-f)
                (when (and (> tag 0) (hash? mode-ht))
                  (hash-set! mode-ht key (cons approach-aid ledger-f)))
                ledger-f]
               [else
                (when (and (> tag 0) (hash? mode-ht))
                  (hash-set! mode-ht key (cons approach-aid frame)))
                frame]))
           (<= (max 0 (- frame start-f)) APPROACH-CAST-GUARD-FRAMES)]
          [else
           (when (and (> tag 0) (hash? mode-ht))
             (hash-remove! mode-ht (cons tag 'approach-cast-start)))
           ;; Synthetic test observations that omit `'orders` still honor <= 24f ledger `'cast-spell`!
           (define has-obs-orders?
             (or (hash-has-key? u 'orders) (hash-has-key? u 'order-ability-id)))
           (and (not has-obs-orders?)
                (> tag 0)
                (in-progress-order-ledger? oledger)
                (let ([trk (order-ledger-unit-active-order oledger tag)])
                  (and (tracked-order? trk)
                       (eq? (tracked-order-kind trk) 'cast-spell)
                       (<= (max 0 (- frame (tracked-order-issued-frame trk)))
                           APPROACH-CAST-GUARD-FRAMES))))])])]))

(define (unit-channel-only-locked? st oledger u frame)
  (define tag (uh-tag u))
  (define claims (squad-ability-state-claims st))
  (define mode-ht (squad-ability-state-mode-last-frame-ht st))
  (or (and (> tag 0) (snipe-channel-locked? claims tag frame))
      (and (> tag 0) (bc-yamato-channel-locked? claims tag frame))
      (spellcaster-channel-protected? u)
      (unit-active-channel-or-approach-cast? u oledger mode-ht frame)))

(define (firing-on-lock? st fp u frame)
  ;; Lock On keeps firing during movement. Match the observed attack and
  ;; buff to this caster, since another Cyclone can lock the same enemy.
  (and (eq? (uh-sym u) 'cyclone)
       (eqv? (hash-ref u 'order-ability-id 0) 23)
       (let-values ([(target _age _cd)
                     (unit-mode-tracker-cyclone-lock-state
                      (squad-ability-state-mode-tracker st) (uh-tag u) frame)])
         (and (positive? target)
              (eqv? target (hash-ref u 'order-target-id 0))
              (let ([enemy (fp-enemy-unit-by-tag fp target)])
                (and enemy (eqv? (hash-ref enemy 'display-type 1) 1)
                     (fp-cyclone-lock-active? enemy)))))))

(define (mobile-backswing-only? st oledger u frame fp sstate)
  (and (hash? u)
       (or (and (memq (uh-sym u) '(colossus tempest))
                (fl> (uh-weapon-cd-frames u) 8.0)) ; physics: post-shot artillery cooldown
           (and (memq sstate '(regroup retreat))
                (fl> (uh-weapon-cd-frames u) 0.0)
                (firing-on-lock? st fp u frame)))
       (not (unit-channel-only-locked? st oledger u frame))
       (not (and (in-progress-order-ledger? oledger)
                 (order-ledger-unit-in-attack-swing?
                  oledger (hash-set u 'weapon-cooldown 0.10) frame))))) ; physics: 0.10s mid-cd sentinel isolates ledger min-lock check

(define (unit-channel-or-swing-locked? st oledger u frame fp [upgrades '()])
  (define (in-reach? tag)
    (define target (fp-enemy-unit-by-tag fp tag))
    (and target
         (eqv? (hash-ref target 'display-type 1) 1)
         (let-values ([(x y) (uh-xy u -999.0 -999.0)]
                      [(tx ty) (uh-xy target 999.0 999.0)])
           (define p (lookup-sim-unit-profile (uh-sym u)))
           (define dx (fl- tx x))
           (define dy (fl- ty y))
           (weapon-in-reach? p (uh-sym target) (uh-flying? target)
                             (fl+ (fl* dx dx) (fl* dy dy))
                             (effective-weapon-range p #f upgrades)
                             (effective-weapon-range p #t upgrades)))))
  (or (unit-channel-only-locked? st oledger u frame)
      (and (in-progress-order-ledger? oledger)
           (let ([u-sec (if (and (hash? u)
                                 (not (hash-has-key? u 'hull-hp))
                                 (fl>= (to-fl (hash-ref u 'weapon-cooldown 0.0) 0.0) 1.9)) ; physics: >=1.9 raw cd without hull-hp is Faster frames (22.4 fps)
                            (hash-set u 'weapon-cooldown (fl/ (uh-weapon-cd-frames u) SC2-FASTER-FPS))
                            u)])
             (order-ledger-unit-in-attack-swing? oledger u-sec #:in-reach? in-reach?)))))

;; Apply the same flight test to proposed destinations after camera clipping,
;; minimap rounding and group splits. A denied flight costs no extra click.
(define (screen-transport-routes fp routes batches)
  (if (zero? (hash-count routes))
      batches
      (filter-map
       (lambda (b)
         (define (safe? tag)
           (define route (hash-ref routes tag #f))
           (cond
             [(not route) #t]
             [else
              (define kind (tactical-command-batch-kind b))
              (define target (tactical-command-batch-target-tag b))
              (define enemy (and (eq? kind 'batch-attack-unit) (fp-enemy-unit-by-tag fp target)))
              (define-values (tx ty)
                (cond
                  [enemy (uh-xy enemy #f #f)]
                  [(or (memq kind '(batch-move batch-attack-pos))
                       (and (eq? kind 'cast-point)
                            (eq? (tactical-command-batch-ability-sym b)
                                 (transport-unload-ability-sym (uh-sym (car route))))))
                   (values (tactical-command-batch-target-x b) (tactical-command-batch-target-y b))]
                  [else (values #f #f)]))
              (not (and (real? tx) (real? ty)
                        (transport-unsafe-route? (car route) (cdr route) (to-fl tx 0.0) (to-fl ty 0.0))))]))
         (define tags (tactical-command-batch-unit-tags b))
         (define safe (filter safe? tags))
         (cond [(null? safe) #f]
               [(equal? safe tags) b]
               [else (struct-copy tactical-command-batch b [unit-tags safe])]))
       batches)))

;; A mixed air group can receive a minimap attack even when no member
;; is in view. Reserve endangered transports before either camera path
;; can issue that attack or select them for a pickup.
(define (step-transport-safety! st fp owner budget ledger effects acted)
  (define on (fairplay-tactical-budget-max-onscreen-batches budget))
  (define off (fairplay-tactical-budget-max-offscreen-batches budget))
  (define f (fairplay-tactical-budget-frame budget))
  (define tr (squad-ability-state-transport-tracker st))
  (define batches '())
  (define routes (make-hasheqv))
  (define threats-for (and (pair? (frame-perception-ally-transports fp))
                           (make-flight-threat-lookup)))
  (for ([u (in-list (frame-perception-ally-transports fp))])
    (define tag (uh-tag u))
    (define sid (owner tag))
    (define-values (x y) (uh-xy u 0.0 0.0))
    (define loaded? (or (positive? (to-fl (hash-ref u 'cargo-space-taken 0) 0.0))
                        (pair? (hash-ref u 'passengers '()))))
    (cond
      [(or (not sid) (hash-ref acted tag #f)) (void)]
      [else
       (define foes
         (if (fp-enemy-aa-within? fp x y 24.0) ; physics: Tempest reach, both radii and two seconds of Prism travel
             (map fp-entry-unit (fp-grid-query-radius (frame-perception-enemy-all-grid fp) x y 24.0))
             '())) ; physics: weapon reach plus escape step
       (define walk (frame-perception-pathing-ref fp))
       (define ship
         (cond
           [(and loaded? walk (not (grid-cell-positive? (walk (exact-floor x) (exact-floor y)))))
            (hash-set u 'ground-safe? #f)]
           [(and (pair? foes) (not loaded?) (eq? (uh-sym u) 'medivac))
            ;; An isolated support ship has no passenger to save under mobile fire.
            (hash-set u 'pickup-nearby?
                      (fp-grid-ormap-within
                       (frame-perception-ally-ground-grid fp) x y TRANSPORT-SAVE-SEARCH-RADIUS
                       (lambda (entry _d2) (transport-race-accepts-unit? 'medivac (fp-entry-sym entry)))
                       #:include-bldgs? #f))]
           [else u]))
       (define threats (and (pair? foes) (threats-for foes)))
       (define dir (and threats
                        (transport-emergency-order ship threats tr f
                                                   (collect-active-danger-zones foes effects f))))
       ;; An observed point unload can still be flying to its destination.
       ;; Preserve its channel unless flight safety requires a turn.
       (cond
         [(and loaded? (transport-unload-channel-locked? u tr tag f))
          (hash-set! acted tag #t)]
         [(and threats (not dir)) (hash-set! routes tag (cons ship threats))])
       (when dir
         (hash-set! acted tag #t)
         (define visible? (and (> on 0) (fairplay-tactical-budget-camera-fixated? budget)
                               (point-in-budget-viewport? budget x y)))
         (define unload? (and visible? (eq? (transport-directive-action dir) 'transport-drop-moving)))
         (define tx (transport-directive-tx dir))
         (define ty (transport-directive-ty dir))
         (define-values (vx vy) (viewport-escape-point budget x y tx ty))
         (define local? (and visible? (or unload? (point-in-budget-viewport? budget vx vy))))
         (define mx (if local? vx (quantize-minimap tx)))
         (define my (if local? vy (quantize-minimap ty)))
         (when (and (or local? (> off 0))
                    (not (unit-channel-or-swing-locked? st ledger u f fp))
                    (or unload? (not (and (in-progress-order-ledger? ledger)
                                           (order-ledger-redundant-p2-reissue? ledger tag 'move 0 mx my f)))))
           (if local? (set! on (sub1 on)) (set! off (sub1 off)))
           (define batch
             (if unload?
                 (tactical-command-batch sid 'single-caster #t 'cast-unit
                                         (transport-unload-ability-sym (uh-sym u)) (list tag) tag #f #f #f)
                 ;; A loaded transport escaping fire needs the same admission
                 ;; window as a retreating army. Keep the original hotkey.
                 (tactical-command-batch sid (if local? 'single-caster 'control-group) local?
                                         'batch-move (if (and loaded? (not local?)) 'urgent-retreat 'move)
                                         (list tag) 0 mx my #f)))
           (set! batches (cons batch batches))))]))
  (values (reverse batches) on off routes))

;; W59-P0-3B: Ready unchanneled Ravager must NOT be excluded from Pass E2 Corrosive Bile
;; casts solely because its Plasma Discharge auto-attack is mid-swing!
(define (ravager-bile-ready-unchanneled? st oledger u frame)
  (and (hash? u)
       (eq? (uh-sym u) 'ravager)
       (not (unit-channel-only-locked? st oledger u frame))
       (not (eq? (hash-ref u 'bile-ready? #t) #f))
       (fl<= (to-fl (hash-ref u 'corrosive-bile-cooldown 0) 0.0) 0.0)
       (>= frame (hash-ref (spell-claims-ravager-bile-ready-frame (squad-ability-state-claims st))
                           (uh-tag u) -1))))

(define (clamp-map-xy v)
  (flmax 24.0 (flmin 176.0 v))) ; physics: standard playable SC2 arena bounds

(define (clamp-playable-xy v [hi 192.0])
  (flmax 4.0 (flmin hi v))) ; physics: 4.0t playable map border margin

(define (uh-flying? u)
  (and (hash? u)
       (or (eq? (hash-ref u 'flying? #f) #t)
           (eq? (hash-ref u 'is-flying #f) #t)
           (eq? (hash-ref u 'flying #f) #t)
           (not (not (memq (uh-sym u)
                           '(overlord overlord-transport overseer overseer-siege-mode
                             observer observer-siege-mode medivac warp-prism warp-prism-phasing
                             raven banshee viking viking-fighter liberator battlecruiser
                             oracle phoenix void-ray carrier tempest mothership
                             mutalisk corruptor brood-lord viper)))))))

(define IMMOBILE-SIEGED-MODE-SYMS
  (hasheq 'siege-tank-sieged #t 'liberator-ag #t
          'lurker-burrowed #t 'lurker-mp-burrowed #t 'widow-mine-burrowed #t
          'roach-burrowed #t 'infestor-burrowed #t 'queen-burrowed #t
          'warp-prism-phasing #t 'observer-siege-mode #t 'overseer-siege-mode #t
          'spine-crawler #t 'spore-crawler #t))

(define (ensure-transport-tracker-synced! st fp frame)
  (when (and (squad-ability-state? st) (frame-perception? fp))
    (define mht (squad-ability-state-mode-last-frame-ht st))
    (define prev-f (hash-ref mht 'last-transport-sync-frame -9999))
    (when (not (= frame prev-f))
      (when (< frame prev-f)
        (set-squad-ability-state-transport-tracker! st (make-transport-tracker))
        (hash-set! mht 'transport-tracker-active? #f))
      (hash-set! mht 'last-transport-sync-frame frame)
      (define has-transports? (pair? (frame-perception-ally-transports fp)))
      (when (or has-transports? (hash-ref mht 'transport-tracker-active? #f))
        (hash-set! mht 'transport-tracker-active? has-transports?)
        (define ag (frame-perception-ally-all-grid fp))
        (define av (spatial-grid-entries ag))
        (define ally-units
          (for/fold ([acc '()]) ([i (in-range (spatial-grid-count ag))])
            (define ae (vector-ref av i))
            (if (fp-entry-bldg? ae) acc (cons (fp-entry-unit ae) acc))))
        (sync-transport-tracker! (squad-ability-state-transport-tracker st) ally-units frame)))))

(define ENEMY-AA-THREAT-SYMS
  (hasheq 'marine #t 'stalker #t 'hydralisk #t 'queen #t 'phoenix #t 'void-ray #t
          'viking-fighter #t 'viking #t 'corruptor #t 'mutalisk #t 'cyclone #t
          'thor #t 'thor-ap #t 'archon #t 'ghost #t 'battlecruiser #t 'carrier #t
          'tempest #t 'liberator #t 'sentry #t 'infestor #t 'widow-mine #t
          'missile-turret #t 'spore-crawler #t 'photon-cannon #t 'bunker #t 'auto-turret #t))

(define (fragile-flyer-recent-hp-loss? st u frame)
  (cond
    [(not (and (squad-ability-state? st) (hash? u))) #f]
    [else
     (define uid (uh-tag u))
     (cond
       [(<= uid 0) #f]
       [else
        (define mht (squad-ability-state-mode-last-frame-ht st))
        (define cur-ehp (fl+ (to-fl (hash-ref u 'hp 40.0) 40.0) (to-fl (hash-ref u 'shield 0.0) 0.0)))
        (define prev (hash-ref mht (cons uid 'fragile-air-ehp) #f))
        (when (and prev (< frame (car prev)))
          (hash-remove! mht (cons uid 'fragile-air-ehp))
          (hash-remove! mht (cons uid 'fragile-air-hit-f))
          (set! prev #f))
        (when (and prev (fl< cur-ehp (fl- (cdr prev) 0.5))) ; physics: >0.5 EHP drop registers incoming fire
          (hash-set! mht (cons uid 'fragile-air-hit-f) frame))
        (when (or (not prev) (not (= frame (car prev))))
          (hash-set! mht (cons uid 'fragile-air-ehp) (cons frame cur-ehp)))
        (define hf (hash-ref mht (cons uid 'fragile-air-hit-f) -9999))
        (and (>= frame hf) (<= (- frame hf) 36))])])) ; physics: 36f (~1.6s) post-hit retreat window

(define (enemy-hash-fog-snapshot? u)
  (and (hash? u)
       (or (eq? (hash-ref u 'snapshot? #f) #t)
           (eq? (hash-ref u 'is-snapshot #f) #t)
           (eqv? (hash-ref u 'display-type 1) 2)
           (eqv? (hash-ref u 'display_type 1) 2))))

(define (enemy-hash-live-visible? u)
  (and (hash? u)
       (not (enemy-hash-fog-snapshot? u))
       (eqv? (or (hash-ref u 'display-type #f) (hash-ref u 'display_type 1)) 1)))

(define (urgent-detector-point budget tx ty)
  (define cx0 (fairplay-tactical-budget-cam-x budget))
  (define cy0 (fairplay-tactical-budget-cam-y budget))
  (define hw0 (flmax 5.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-w budget)) 1.5)))
  (define hh0 (flmax 4.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-h budget)) 1.5)))
  (values (flmax (fl- cx0 hw0) (flmin (fl+ cx0 hw0) tx))
          (flmax (fl- cy0 hh0) (flmin (fl+ cy0 hh0) ty))))

;; A detector can leave the anti-air warning radius without losing the
;; cloaked targets its squad is shooting. Keep the original escape direction.
(define (covered-escape fp nearby ux uy dx dy budget)
  (define grid (frame-perception-enemy-all-grid fp))
  (define reach 10.5) ; physics: 11 tile detection radius with half a tile of margin
  (define farthest
    (for/fold ([d #f]) ([e (in-list nearby)])
      (define target (fp-entry-unit e))
      (if (and (enemy-hash-live-visible? target)
               (eqv? (hash-ref target 'cloak #f) 2) ; physics: CloakedDetected
               (not (hash-ref target 'is-shimmer? #f)))
          (flmax (or d 0.0) (dist2d ux uy (fp-entry-x e) (fp-entry-y e)))
          d)))
  (and farthest (fl< farthest reach)
       (let* ([step (fl- reach farthest)]
              [x (clamp-playable-xy (fl+ ux (fl* step dx)))]
              [y (clamp-playable-xy (fl+ uy (fl* step dy)))])
         (define-values (tx ty) (urgent-detector-point budget x y))
         (and (point-in-budget-viewport? budget ux uy)
              (fl= x tx) (fl= y ty)
              (not (fp-grid-ormap-within
                    grid x y (fl+ step 15.5) ; physics: Tempest range plus firing margin
                    (lambda (e d2)
                      (define r (enemy-aa-air-range (fp-entry-unit e)))
                      (or (and (hash-has-key? ENEMY-AA-THREAT-SYMS (fp-entry-sym e))
                               (<= d2 (sqr FRAGILE-FLYER-AA-RETREAT-RADIUS)))
                          (and (fl> r 0.0)
                               (<= (point-segment-dist-sq (fp-entry-x e) (fp-entry-y e) ux uy x y)
                                   (sqr (fl+ r FRAGILE-FLYER-AA-ARC-BUFFER-TILES))))))))
              (cons x y)))))

(define (fragile-flyer-aa-retreat-target st fp u map-nat-x map-nat-y frame
                                          #:parent-view [parent-view #f]
                                          #:escort-budget [escort-budget #f])
  (cond
    [(not (and (frame-perception? fp) (hash? u))) #f]
    [(not (fragile-flyer-type? (uh-sym u))) #f]
    [else
     (define usym (uh-sym u))
     (define-values (ux uy) (uh-xy u map-nat-x map-nat-y))
     (define lost-hp? (fragile-flyer-recent-hp-loss? st u frame))
     (define u-en (to-fl (hash-ref u 'energy 0.0) 0.0))
     (define u-hp (to-fl (hash-ref u 'hp 100.0) 100.0))
     (define u-mhp (flmax 1.0 (to-fl (hash-ref u 'max-hp u-hp) u-hp)))
     (define u-hp-frac (fl/ u-hp u-mhp))
     (define u-sh (to-fl (hash-ref u 'shield (hash-ref u 'shields (if (eq? usym 'oracle) 60.0 0.0))) 0.0))
     (define u-msh (flmax 0.0 (to-fl (hash-ref u 'max-shield (hash-ref u 'max-shields (if (eq? usym 'oracle) 60.0 0.0))) 0.0)))
     (define u-sh-frac (if (fl> u-msh 0.0) (fl/ u-sh u-msh) 1.0))
     ;; W68-P0-3: Scan enemy AA firing arcs (`air_range + 1.5t`) plus standard retreat radius
     (define nearby
       (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                             ux uy (flmax FRAGILE-FLYER-AA-RETREAT-RADIUS 15.5))) ; physics: Tempest range plus firing margin
     (define-values (near-aa aa-in-arc-cnt nearest-arc-aa)
       (for/fold ([best #f] [bd 999.0] [acnt 0] [abest #f] [abd 999.0] #:result (values best acnt abest))
                 ([ee (in-list nearby)])
         (define esym (fp-entry-sym ee))
         (define eu (fp-entry-unit ee))
         (define d0 (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)))
         (define ar0 (if (hash? eu) (enemy-aa-air-range eu) 0.0))
         (define in-arc? (and (fl> ar0 0.0) (fl<= d0 (fl+ ar0 FRAGILE-FLYER-AA-ARC-BUFFER-TILES)))) ; physics: air_range + 1.5t firing arc
         (define in-base-aa?
           (and (fl<= d0 FRAGILE-FLYER-AA-RETREAT-RADIUS)
                (or (hash-has-key? ENEMY-AA-THREAT-SYMS esym)
                    (and (eq? esym 'widow-mine-burrowed) (fl<= d0 6.5))))) ; physics: 5.0t Widow Mine range + 1.5t buffer
         (values (if (and in-base-aa? (fl< d0 bd)) ee best)
                 (if (and in-base-aa? (fl< d0 bd)) d0 bd)
                 (if in-arc? (+ acnt 1) acnt)
                 (if (and in-arc? (fl< d0 abd)) ee abest)
                 (if (and in-arc? (fl< d0 abd)) d0 abd))))
     ;; W68-P0-3: Healthy >=75e Raven in commit backed by >=12 AA supply is exempt ONLY when
     ;; NOT taking damage, >=70% HP, and <3 AA units have it inside their firing arcs!
     (define raven-commit-aa-exempt?
       (and (eq? usym 'raven)
            (not lost-hp?)
            (fl>= u-hp-frac 0.70) ; physics: <70% HP Raven never exempt from AA disengage
            (fl>= u-en 50.0) ; sc2-constant: >=50.0e Raven holds Interference Matrix / AAM charge
            parent-view
            (eq? (squad-view-state parent-view) 'commit)
            (let* ([ag (frame-perception-ally-all-grid fp)]
                   [local-aa-sup
                    (for/fold ([s 0.0]) ([ae (in-list (fp-grid-query-radius ag ux uy 18.0))]) ; physics: 18.0t allied AA escort screen
                      (if (and (not (fp-entry-bldg? ae))
                               (or (fp-entry-anti-air? ae) (hash-has-key? ENEMY-AA-THREAT-SYMS (fp-entry-sym ae))))
                          (fl+ s (fp-entry-sup ae))
                          s))]
                   [parent-aa-sup
                    (if (fl<= (dist2d ux uy (squad-view-centroid-x parent-view) (squad-view-centroid-y parent-view)) 22.0) ; physics: 22.0t parent escort proximity
                        (for/fold ([s 0.0]) ([ptag (in-list (squad-view-unit-tags parent-view))])
                          (define pu (fp-ally-unit-by-tag fp ptag))
                          (define psym (and pu (uh-sym pu)))
                          (if (and pu (hash-has-key? ENEMY-AA-THREAT-SYMS psym))
                              (fl+ s (to-fl (sc2-supply-cost psym) 2.0))
                              s))
                        0.0)]
                   [eff-aa-sup (flmax local-aa-sup parent-aa-sup)])
              (and (fl>= eff-aa-sup 12.0) ; governor-param: >=12.0 allied AA supply exempts healthy >=50e Raven during commit
                   (or (< aa-in-arc-cnt FRAGILE-FLYER-AA-CLUSTER-RETREAT-COUNT)
                       (fl>= eff-aa-sup (fl* 6.0 (exact->inexact aa-in-arc-cnt)))))))) ; governor-param: >=6.0 allied AA supply per enemy AA arc screens air-vanguard Raven
     (define oracle-arc-retreat?
       (and (eq? usym 'oracle)
            (or (>= aa-in-arc-cnt FRAGILE-FLYER-AA-CLUSTER-RETREAT-COUNT) ; physics: >=3 AA units target Oracle inside air_range + 1.5t
                (and (> aa-in-arc-cnt 0)
                     (or (fl< u-sh-frac FRAGILE-FLYER-ORACLE-SHIELD-RETREAT-FRAC) ; physics: Oracle shields dropped <55% inside AA arc
                         (fl< u-hp-frac 0.99))))))
     (define viper-arc-retreat?
       (and (eq? usym 'viper)
            (if (and (fl>= u-en 125.0) ; physics: >=125e spell-ready Viper commits to PBomb/Abduct cast window unless near-lethal or <=6.8t
                     (fl>= u-hp-frac 0.45) ; physics: >=67.5/150 HP survives 1 AA volley to finish cast
                     (not (and nearest-arc-aa (fl<= (dist2d ux uy (fp-entry-x nearest-arc-aa) (fp-entry-y nearest-arc-aa)) 6.8))))
                #f
                (or (>= aa-in-arc-cnt FRAGILE-FLYER-AA-CLUSTER-RETREAT-COUNT) ; physics: >=3 AA units target Viper inside air_range + 1.5t
                    (and (> aa-in-arc-cnt 0)
                         (or (fl< u-en 75.0) ; physics: cast-spent Viper (<75e) inside AA arc
                             (fl< u-hp-frac 0.65))) ; physics: damaged Viper (<65% HP) inside AA arc
                    lost-hp?))))
     (define should-retreat?
       (and (not raven-commit-aa-exempt?)
            (case usym
              [(viper) viper-arc-retreat?]
              [(oracle) (or oracle-arc-retreat? near-aa lost-hp?)]
              [else (or near-aa (> aa-in-arc-cnt 0) lost-hp?)])))
     (define threat-e
       (and should-retreat?
            (or nearest-arc-aa
                near-aa
                (and lost-hp? (fp-grid-nearest (frame-perception-enemy-all-grid fp) ux uy 16.0))))) ; physics: 16.0t damage scan
     (cond
       [(not should-retreat?) #f]
       [else
        (define anch-x (if parent-view (squad-view-centroid-x parent-view) map-nat-x))
        (define anch-y (if parent-view (squad-view-centroid-y parent-view) map-nat-y))
        (define-values (bx0 by0)
          (if threat-e
              (let* ([adx (fl- ux (fp-entry-x threat-e))]
                     [ady (fl- uy (fp-entry-y threat-e))]
                     [ad (flmax 1.0 (flsqrt (fl+ (fl* adx adx) (fl* ady ady))))]
                     [hdx (fl- map-nat-x ux)]
                     [hdy (fl- map-nat-y uy)]
                     [hd (flmax 1.0 (flsqrt (fl+ (fl* hdx hdx) (fl* hdy hdy))))])
                (values (fl+ (fl* 0.65 (fl/ adx ad)) (fl* 0.35 (fl/ hdx hd))) ; physics: 65% away from AA + 35% homeward
                        (fl+ (fl* 0.65 (fl/ ady ad)) (fl* 0.35 (fl/ hdy hd)))))
              (let* ([hdx (fl- anch-x ux)]
                     [hdy (fl- anch-y uy)]
                     [hd (flmax 1.0 (flsqrt (fl+ (fl* hdx hdx) (fl* hdy hdy))))])
                (values (fl/ hdx hd) (fl/ hdy hd)))))
        (define bd0 (flmax 0.001 (flsqrt (fl+ (fl* bx0 bx0) (fl* by0 by0)))))
        (define dx (fl/ bx0 bd0))
        (define dy (fl/ by0 bd0))
        (or (and escort-budget parent-view
                 (memq usym '(observer overseer raven))
                 (memq (squad-view-state parent-view) '(stage commit defend))
                 (not lost-hp?) (zero? aa-in-arc-cnt)
                 (pair? (frame-perception-enemy-cloaked-or-burrowed fp))
                 (covered-escape fp nearby ux uy dx dy escort-budget))
            (cons (clamp-playable-xy (fl+ ux (fl* FRAGILE-FLYER-ESCAPE-STEP-TILES dx)))
                  (clamp-playable-xy (fl+ uy (fl* FRAGILE-FLYER-ESCAPE-STEP-TILES dy)))))])]))

;; W68-P0-3: Unified CG 3 rear-of-centroid standoff anchor (3.5..5.0t behind frontline centroid
;; along the vector directly away from nearest enemy combat threat).
;; Returns (values anchor-x anchor-y threat-ux threat-uy front-cx front-cy).
(define (compute-squad-caster-rear-standoff-anchor fp front-cx front-cy fallback-ex fallback-ey
                                                   #:standoff-tiles [standoff 4.0])
  (define fcx (to-fl front-cx 32.0))
  (define fcy (to-fl front-cy 32.0))
  (define clamped-standoff
    (flmax CASTER-REAR-STANDOFF-MIN-TILES
           (flmin CASTER-REAR-STANDOFF-SPENT-TILES (to-fl standoff 4.0)))) ; physics: 3.5..5.0t rear standoff band
  (define near-ec
    (and (frame-perception? fp)
         (for/fold ([best #f] [bd 24.001] #:result best) ; physics: 24.0t tactical enemy combat threat scan
                   ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) fcx fcy 24.0))])
           (if (and (not (fp-entry-bldg? ee))
                    (fp-entry-combat? ee)
                    (not (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed mule larva egg
                                                   overlord overlord-transport observer observer-siege-mode))))
               (let ([d0 (dist2d fcx fcy (fp-entry-x ee) (fp-entry-y ee))])
                 (if (fl< d0 bd) (values ee d0) (values best bd)))
               (values best bd)))))
  (define ex (if near-ec (fp-entry-x near-ec) (to-fl fallback-ex (fl+ fcx 10.0))))
  (define ey (if near-ec (fp-entry-y near-ec) (to-fl fallback-ey fcy)))
  (define dx (fl- ex fcx))
  (define dy (fl- ey fcy))
  (define dn (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
  (define tux (fl/ dx dn))
  (define tuy (fl/ dy dn))
  (values (clamp-playable-xy (fl- fcx (fl* clamped-standoff tux)))
          (clamp-playable-xy (fl- fcy (fl* clamped-standoff tuy)))
          tux
          tuy
          fcx
          fcy))

(define (parent-front-ground-cluster fp parent-view pcx pcy ux0 uy0)
  (define gnd-pts
    (for/fold ([acc '()]) ([t (in-list (squad-view-unit-tags parent-view))])
      (define u (fp-ally-unit-by-tag fp t))
      (if (and u (not (uh-flying? u)))
          (let-values ([(gx gy) (uh-xy u pcx pcy)])
            (cons (vector gx gy (fl+ (fl* (fl- gx pcx) ux0) (fl* (fl- gy pcy) uy0))) acc))
          acc)))
  (cond
    [(pair? gnd-pts)
     (define max-p (for/fold ([mp -1e9]) ([v (in-list gnd-pts)]) (flmax mp (vector-ref v 2))))
     (define front-pts (filter (lambda (v) (fl>= (vector-ref v 2) (fl- max-p 3.5))) gnd-pts)) ; physics: 3.5t front ground cluster depth
     (define fn (exact->inexact (max 1 (length front-pts))))
     (define-values (sx sy)
       (for/fold ([ax 0.0] [ay 0.0]) ([v (in-list front-pts)])
         (values (fl+ ax (vector-ref v 0)) (fl+ ay (vector-ref v 1)))))
     (values (fl/ sx fn) (fl/ sy fn) max-p)]
    [else
     (define max-p
       (for/fold ([mp 0.0]) ([t (in-list (squad-view-unit-tags parent-view))])
         (define u (fp-ally-unit-by-tag fp t))
         (if u
             (let-values ([(gx gy) (uh-xy u pcx pcy)])
               (flmax mp (fl+ (fl* (fl- gx pcx) ux0) (fl* (fl- gy pcy) uy0))))
             mp)))
     (values pcx pcy max-p)]))

(define (transport-channeling-unload? u)
  (and (hash? u)
       (let ([oab (hash-ref u 'order-ability-id 0)])
         (not (not (memv oab '(395 396 397 913 914 915 1408 1409 1410 3669 3670)))))))

;; KD8 took about 32 loops to detonate in replay 5210072. Ranged
;; attackers often stop to fire. Lead closing melee only, keeping
;; the projected blast clear of the current friendly ground line.
(define kd8-delay 32) ; physics: observed detonation delay
(define kd8-radius 2.0) ; physics: KD8 blast radius
(define (kd8-allies-near? fp x y)
  (fp-grid-ormap-within
   (frame-perception-ally-all-grid fp) x y
   (+ kd8-radius 2.0) ; physics: allow for large ground unit radii
   (lambda (a d2)
     (and (not (fp-entry-air? a)) (not (fp-entry-bldg? a))
          (<= d2 (sqr (+ kd8-radius (unit-collision-radius (fp-entry-sym a)))))))))
(define (kd8-intercept fp ee ux uy)
  (define x (fp-entry-x ee))
  (define y (fp-entry-y ee))
  (define motion (hash-ref (frame-perception-enemy-motion fp) (fp-entry-tag ee) #f))
  (cond
    [(and motion (sc2-unit-can-attack-ground? (fp-entry-sym ee))
          (<= (hash-ref (sc2-unit-combat-stats (fp-entry-sym ee)) 'ground-range)
              1.8)) ; physics: same melee reach as ground-melee-bucket?
     (define dx (fp-motion-dx motion))
     (define dy (fp-motion-dy motion))
     (define closing (+ (* (- ux x) dx) (* (- uy y) dy)))
     (define travel (sqrt (+ (sqr dx) (sqr dy))))
     ;; Leave room for the two units to meet outside the blast.
     (define room (- (dist2d ux uy x y) kd8-radius (unit-collision-radius 'reaper)
                     (unit-collision-radius (fp-entry-sym ee))))
     (cond
       [(and (positive? closing) (positive? room))
        (define scale (min (/ kd8-delay (fp-motion-loops motion))
                           (/ closing (sqr travel)) (/ room travel)))
        (define px (+ x (* scale dx)))
        (define py (+ y (* scale dy)))
        (if (kd8-allies-near? fp px py) (values x y) (values px py))]
       [else (values x y)])]
    [else (values x y)]))

;; Match the simulator's edge-to-edge siege dead zone in both directions.
(define (ground-weapon-reaches? attacker target d2)
  (define radii (+ (unit-collision-radius attacker) (unit-collision-radius target)))
  (and (or (not (eq? attacker 'siege-tank-sieged))
           (>= d2 (sqr (+ radii 2.0)))) ; physics: deployed Tank minimum range
       (<= d2 (sqr (+ radii (hash-ref (sc2-unit-combat-stats attacker) 'ground-range))))))

(define (ground-attacker-in-return-range? fp enemy [leaving null])
  (fp-grid-ormap-within
   (frame-perception-ally-all-grid fp) (fp-entry-x enemy) (fp-entry-y enemy)
   16.0 ; physics: counter-siege range plus both Tank radii
   (lambda (a d2)
     (define sym (fp-entry-sym a))
     (define u (fp-entry-unit a))
     (and (not (memv (fp-entry-tag a) leaving))
          (not (fp-entry-true-worker? a))
          (not (fp-entry-hallucination? a))
          (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE sym)
          (sc2-unit-can-attack-ground? sym)
          (not (eq? sym 'liberator)) ; only Defender Mode fires at ground units
          (>= (uh-progress u) SC2-BUILD-COMPLETE-PROGRESS)
          (or (not (eq? sym 'photon-cannon)) (armed-cannon? u))
          (or (not (eq? sym 'bunker))
              (for/or ([p (in-list (or (hash-ref u 'passengers #f) '()))])
                (define ps (and (hash? p) (hash-ref p 'type #f)))
                (and (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE ps)
                     (sc2-unit-can-attack-ground? ps))))
          (ground-weapon-reaches? sym (fp-entry-sym enemy) d2)))))

(define (scv-repair-target u)
  (define (target ab tag)
    (and (memv ab '(168 316 3685)) (exact-positive-integer? tag) tag))
  (or (target (hash-ref u 'order-ability-id 0) (hash-ref u 'order-target-id 0))
      (let ([orders (hash-ref u 'orders #f)])
        (and (list? orders)
             (for/or ([o (in-list orders)] #:when (hash? o))
               (target (hash-ref o 'ability-id 0)
                       (or (hash-ref o 'target-unit-tag #f)
                           (hash-ref o 'target-id #f) (hash-ref o 'target-tag #f))))))))

;; Repair orders outlast the spell retry window. Share the same occupied
;; slots across group pulls and individual casts, including offscreen SCVs.
;; An observed order replaces its pending claim and lasts only this frame.
(define (sync-repair-crews! fp claims frame evacuating-workers)
  (define workers (make-hasheqv))
  (define observed '())
  (for ([u (in-list (frame-perception-ally-workers fp))]
        #:when (eq? (uh-sym u) 'scv))
    (define tag (uh-tag u))
    (define target (scv-repair-target u))
    (when (and target (> tag 0) (not (set-member? evacuating-workers tag)))
      (hash-set! workers tag target)
      (set! observed (cons (unit-claim 'repair target tag frame (add1 frame)) observed))))
  (define retained
    (for/list ([c (in-list (spell-claims-unit-claims claims))]
               #:when
               (or (not (eq? (unit-claim-ability c) 'repair))
                   (let ([tag (unit-claim-caster-tag c)])
                     (and (not (hash-has-key? workers tag))
                          (not (set-member? evacuating-workers tag))
                          (fp-ally-unit-by-tag fp tag)
                          (fp-ally-unit-by-tag fp (unit-claim-target-tag c))
                          (begin (hash-set! workers tag (unit-claim-target-tag c)) #t)))))
      c))
  (set-spell-claims-unit-claims! claims (append observed retained))
  workers)

;; Fortifications still get emergency repairs against air and cannon pressure.
;; An uncontested siege can keep killing replacement crews at the same site.
(define (exposed-repair-site? fp target x y)
  (define structure? (sc2-unit-attr-has-any? (uh-sym target) SC2-UNIT-ATTR-STRUCTURE))
  (define fort? (memq (uh-sym target) '(bunker planetary-fortress missile-turret)))
  (fp-grid-ormap-within
   (frame-perception-enemy-all-grid fp) x y
   16.0 ; physics: Carrier leash or deployed Tank range plus collision radii
   (lambda (e d2)
     (define es (fp-entry-sym e))
     (cond
       [(eq? es 'siege-tank-sieged)
        (and (not (fp-entry-hallucination? e))
             (enemy-hash-live-visible? (fp-entry-unit e))
             (ground-weapon-reaches? es 'scv d2)
             (not (ground-attacker-in-return-range? fp e)))]
       [fort? #f]
       ;; Under direct fire, consider the whole building footprint and
       ;; check whether an ally can cover the repairs.
       [(and structure? (not (fp-entry-air? e)) (not (fp-entry-bldg? e)))
        (and (fp-entry-combat? e) (not (fp-entry-hallucination? e))
             (enemy-hash-live-visible? (fp-entry-unit e))
             (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE es)
             (sc2-unit-can-attack-ground? es)
             (ground-weapon-reaches? es (uh-sym target) d2)
             (not (ground-attacker-in-return-range? fp e)))]
       [(eq? es 'photon-cannon)
        (and (<= d2 (sqr cannon-worker-range)) (armed-cannon? (fp-entry-unit e)))]
       [else
        (and (fp-entry-air? e)
             (not (fp-entry-hallucination? e))
             (not (fp-entry-bldg? e))
             (not (eq? es 'liberator)) ; only Defender Mode fires at ground units
             (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE es)
             (sc2-unit-can-attack-ground? es)
             (ground-weapon-reaches? es 'scv d2)
             (unanswered-aircraft? fp (fp-entry-unit e) (fp-entry-x e) (fp-entry-y e)
                                   (unit-collision-radius es)))]))))

(define (resolve-target-id-xy fp tid)
  (cond
    [(or (not (frame-perception? fp)) (<= tid 0)) #f]
    [else
     (define u (or (fp-enemy-unit-by-tag fp tid)
                   (fp-ally-unit-by-tag fp tid)))
     (cond
       [(fp-entry? u) (cons (fp-entry-x u) (fp-entry-y u))]
       [(hash? u)
        (define rx (hash-ref u 'x #f))
        (define ry (hash-ref u 'y #f))
        (and (real? rx) (real? ry) (cons (to-fl rx 0.0) (to-fl ry 0.0)))]
       [else #f])]))

;; Extracts `(cons tx ty)` when `u` is under an active `MOVE` / `PATROL` / `ATTACK-MOVE` order.
(define (resolve-unit-active-move-target u fp oledger)
  (cond
    [(or (not (hash? u))
         (hash-ref IMMOBILE-SIEGED-MODE-SYMS (uh-sym u) #f)
         (eq? (hash-ref u 'burrowed #f) #t)
         (eq? (hash-ref u 'is-burrowed #f) #t))
     #f]
    [else
     (define ords (let ([v (hash-ref u 'orders '())]) (if (list? v) v '())))
     (define ord0 (and (pair? ords) (hash? (car ords)) (car ords)))
     (define ab-id
       (let ([top-id (hash-ref u 'order-ability-id 0)])
         (if (and (exact-integer? top-id) (> top-id 0))
             top-id
             (if ord0
                 (let ([oid0 (hash-ref ord0 'ability-id (hash-ref ord0 'ability_id 0))])
                   (if (exact-integer? oid0) oid0 0))
                 0))))
     (define ab-sym
       (or (hash-ref u 'order-ability-sym #f)
           (and ord0 (hash-ref ord0 'ability #f))))
     (define move-or-atk-eng?
       (or (memv ab-id '(16 17 19 23)) ; physics: SC2 16 MOVE, 17 PATROL, 19 SCAN_MOVE, 23 ATTACK
           (memq ab-sym '(move patrol attack attack-pos attack-move scan-move))))
     (define eng-xy
       (and move-or-atk-eng?
            (let ([rx (or (hash-ref u 'order-target-x #f)
                          (and ord0 (or (hash-ref ord0 'target-x #f)
                                        (hash-ref ord0 'tx #f)
                                        (hash-ref ord0 'x #f))))]
                  [ry (or (hash-ref u 'order-target-y #f)
                          (and ord0 (or (hash-ref ord0 'target-y #f)
                                        (hash-ref ord0 'ty #f)
                                        (hash-ref ord0 'y #f))))]
                  [tid (let ([t0 (hash-ref u 'order-target-id 0)])
                         (if (and (exact-integer? t0) (> t0 0))
                             t0
                             (if ord0
                                 (let ([ot (hash-ref ord0 'target-id (hash-ref ord0 'target_tag 0))])
                                   (if (exact-integer? ot) ot 0))
                                 0)))])
              (cond
                [(and (real? rx) (real? ry))
                 (cons (to-fl rx 0.0) (to-fl ry 0.0))]
                [(> tid 0)
                 (resolve-target-id-xy fp tid)]
                [else #f]))))
     (or eng-xy
         (and (in-progress-order-ledger? oledger)
              (let* ([uid (uh-tag u)]
                     [to (and (> uid 0) (order-ledger-unit-active-order oledger uid))])
                (and (tracked-order? to)
                     (memq (tracked-order-kind to) '(move kite attack-pos attack-unit))
                     (let ([lx (tracked-order-target-x to)]
                           [ly (tracked-order-target-y to)]
                           [ltid (tracked-order-target-id to)])
                       (cond
                         [(and (real? lx) (real? ly))
                          (cons (to-fl lx 0.0) (to-fl ly 0.0))]
                         [(and (exact-integer? ltid) (> ltid 0))
                          (resolve-target-id-xy fp ltid)]
                         [else #f]))))))]))

(define (bypass-point-clear-of-structures? fp bx by)
  (cond
    [(not (frame-perception? fp)) #t]
    [else
     (define (grid-blocks? g)
       (for/or ([e (in-list (fp-grid-query-radius g bx by 3.5))]) ; physics: 3.5t max TownHall half-footprint + unit radius
         (and (fp-entry-bldg? e)
              (let* ([bh (fp-entry-unit e)]
                     [bsym (if (hash? bh) (uh-sym bh) (fp-entry-sym e))])
                (and (not (memq bsym '(supply-depot-lowered creep-tumor creep-tumor-burrowed creep-tumor-queen)))
                     (let ([clr (if (memq (fp-entry-sym e)
                                          '(nexus command-center orbital-command planetary-fortress
                                            hatchery lair hive))
                                    2.9 ; physics: 5x5 TownHall half-width 2.5t + 0.4t unit radius
                                    1.8)]) ; physics: 3x3/2x2 structure footprint clearance
                       (fl< (dist2d bx by (fp-entry-x e) (fp-entry-y e)) clr)))))))
     (and (not (grid-blocks? (frame-perception-ally-all-grid fp)))
          (not (grid-blocks? (frame-perception-enemy-all-grid fp))))]))

;; Once there is less than a blast diameter of travel left, a safe click
;; beyond the mineral line can still detonate among the workers. Check the
;; final viewport command, including steering orders intended as escapes.
(define (nova-landing-order fp ball x y tx ty clamp)
  (define left (hash-ref ball 'remaining-frames #f))
  ;; The timer reaches zero on the explosion loop, with no further movement.
  (define reach (and (exact-positive-integer? left) (* (sub1 left) DISRUPTOR-NOVA-SPEED-PER-FRAME)))
  (define radius DISRUPTOR-NOVA-FF-CHECK-RADIUS)
  (define ground (frame-perception-ally-ground-grid fp))
  (define (miner? e)
    (and (or (fp-entry-true-worker? e) (memq (fp-entry-sym e) '(mule drone-burrowed)))
         (ground-nova-vulnerable-unit? (fp-entry-unit e))))
  (cond
    [(and reach (zero? reach)) (values #f #f)]
    [(or (not reach) (> reach (* 2.0 radius))
         (not (fp-grid-nearest ground x y (+ reach radius) #:pred miner?)))
     (values tx ty)]
    [else
     (define walk (frame-perception-pathing-ref fp))
     (define (landing ax ay)
       (define d (dist2d x y ax ay))
       (define f (if (> d reach) (/ reach d) 1.0))
       (values (+ x (* f (- ax x))) (+ y (* f (- ay y)))))
     (define (trace-flight ax ay)
       (define-values (px py) (landing ax ay))
       ;; SC2 may detour to either side of a structure. Estimate exposure
       ;; at the last clear point instead of inside an unreachable footprint.
       (define steps (max 1 (exact-ceiling (/ (dist2d x y px py) 0.5)))) ; physics: half-tile path samples
       (let loop ([i 1] [last-x x] [last-y y])
         (define f (/ i steps))
         (define sx (+ x (* f (- px x))))
         (define sy (+ y (* f (- py y))))
         (cond
           [(or (and walk (not (grid-cell-positive? (walk (exact-floor sx) (exact-floor sy)))))
                (not (bypass-point-clear-of-structures? fp sx sy)))
            (values last-x last-y #f)]
           [(= i steps) (values px py #t)]
           [else (loop (add1 i) sx sy)])))
     (define-values (px py direct?) (trace-flight tx ty))
     (cond
       [(and direct? (not (fp-grid-nearest ground px py radius #:pred miner?)))
        (values tx ty)]
       [else
        ;; Preserve profitable trades using the same impact score as casting.
        ;; Compare only nearby ground units. A tie favors fewer allies in the
        ;; safety margin, then continuing a Move without spending a command.
        (define (nearby grid)
          (map fp-entry-unit
               (fp-grid-query-radius grid x y (+ reach radius 0.25) ; physics: ally splash margin
                                     #:include-bldgs? #f)))
        (define allies (nearby ground))
        (define enemies (nearby (frame-perception-enemy-ground-grid fp)))
        (define (impact ax ay)
          (nova-impact-score-net-score (score-purification-nova-impact ax ay enemies allies)))
        (define (exposure ax ay)
          (fp-grid-count-within ground ax ay radius #:pred miner?))
        (define bx tx)
        (define by ty)
        (define original-risk (exposure px py))
        (define risk original-risk)
        ;; A detour makes a predicted hit uncertain. Don't replace it with
        ;; a known losing trade just to get an unobstructed flight.
        (define score (if direct? (impact px py) (min 0.0 (impact px py))))
        (define (try! ax ay keep?)
          (define-values (ex ey clear?) (trace-flight ax ay))
          (when clear?
            (define cost (exposure ex ey))
            (define net (impact ex ey))
            ;; A shorter route past the army can run into a second group of
            ;; miners. Require a profitable hit before exposing more of them.
            (when (and (or (<= cost original-risk) (> net 0.0))
                       (or (> net score)
                           (and (= net score)
                                (or (< cost risk)
                                    (and (= cost risk) (or keep? (not direct?)))))))
              (set! direct? #t)
              (set! risk cost)
              (set! score net)
              (set! bx (and (not keep?) ax))
              (set! by (and (not keep?) ay)))))
        (define ox (hash-ref ball 'order-target-x #f))
        (define oy (hash-ref ball 'order-target-y #f))
        (when (and (eqv? (hash-ref ball 'order-ability-id 0) 16) ; physics: SC2 Move
                   (real? ox) (real? oy))
          (try! (to-fl ox x) (to-fl oy y) #t))
        (for ([i (in-range 16)]) ; physics: sample the reachable circle every 22.5 degrees
          (define angle (* i (/ pi 8.0)))
          (define-values (ax ay) (clamp (+ x (* reach (cos angle))) (+ y (* reach (sin angle)))))
          (try! ax ay #f))
        (values bx by)])]))

(define KINEMATIC-ROT-CYCLE '(1 5 2 4 3)) ; physics: rot-idx * pi/3 -> +60, -60, +120, -120, 180 deg

(define (next-kinematic-rot-idx used-rot)
  (let loop ([xs KINEMATIC-ROT-CYCLE])
    (cond
      [(or (null? xs) (null? (cdr xs))) (car KINEMATIC-ROT-CYCLE)]
      [(= (car xs) used-rot) (cadr xs)]
      [else (loop (cdr xs))])))

(define (ordered-rot-candidates start-rot)
  (define r0 (if (memv start-rot KINEMATIC-ROT-CYCLE) start-rot 1))
  (let loop ([xs KINEMATIC-ROT-CYCLE] [before '()])
    (cond
      [(null? xs) KINEMATIC-ROT-CYCLE]
      [(= (car xs) r0) (append xs (reverse before))]
      [else (loop (cdr xs) (cons (car xs) before))])))

;; Projects a wedged unit onto a `4.5..7.5t` bypass ray rotated by `rot-idx * pi/3`,
;; honoring `pathable?` (`sc2-grid-pathable?`) and non-lowered structure footprints.
(define (compute-kinematic-bypass-point ux uy tx ty rot-idx
                                        #:unit [u #f]
                                        #:fp [fp #f]
                                        #:pathable? [pathable? #f]
                                        #:max-x [max-x 192.0]
                                        #:max-y [max-y 192.0])
  (define eff-pathable?
    (or (and (procedure? pathable?) pathable?)
        (and (hash? u)
             (let ([up (hash-ref u 'pathable? #f)])
               (and (procedure? up) up)))))
  (define flying? (and (hash? u) (uh-flying? u)))
  (define base-ang (real->double-flonum (atan (fl- ty uy) (fl- tx ux))))
  (define rot-cands (ordered-rot-candidates rot-idx))
  (define radii
    (list 6.0 ; physics: nominal 6.0t midpoint inside [4.5..7.5t] bypass annulus
          KINEMATIC-WATCHDOG-BYPASS-MIN-TILES
          KINEMATIC-WATCHDOG-BYPASS-MAX-TILES))
  (define pi-over-3 (fl/ pi 3.0)) ; physics: 60 deg (pi/3) sector rotation quantum
  (or (for*/first ([ridx (in-list rot-cands)]
                   [rad (in-list radii)]
                   #:when #t
                   [ang (in-value (fl+ base-ang (fl* (exact->inexact ridx) pi-over-3)))]
                   [bx (in-value (clamp-playable-xy (fl+ ux (fl* rad (flcos ang))) max-x))]
                   [by (in-value (clamp-playable-xy (fl+ uy (fl* rad (flsin ang))) max-y))]
                   [mx (in-value (fl* 0.5 (fl+ ux bx)))]
                   [my (in-value (fl* 0.5 (fl+ uy by)))]
                   #:when (and (fl>= (dist2d ux uy bx by) 3.5) ; physics: >=3.5t net step avoids border no-op
                               (or flying?
                                   (and (or (not eff-pathable?)
                                            (and (eff-pathable? bx by)
                                                 (eff-pathable? mx my)))
                                        (bypass-point-clear-of-structures? fp bx by)))))
        (list bx by ridx))
      (let* ([ridx (car rot-cands)]
             [ang (fl+ base-ang (fl* (exact->inexact ridx) pi-over-3))]
             [bx (clamp-playable-xy (fl+ ux (fl* 6.0 (flcos ang))) max-x)] ; physics: 6.0t fallback bypass step
             [by (clamp-playable-xy (fl+ uy (fl* 6.0 (flsin ang))) max-y)])
        (list bx by ridx))))

;; Universal race-agnostic per-unit kinematic progress watchdog.
;; Maintains `progress-ht`: `tag -> #(anchor-x anchor-y since-frame rot-idx)`.
;; Returns `(cons bypass-x bypass-y)` when a unit under active MOVE/ATTACK-MOVE with
;; `dist(u, target) > 4.5t` and `weapon-cooldown == 0` displaces `< 1.75t` over `>= 90` frames.
(define (step-unit-kinematic-watchdog! progress-ht u frame
                                       #:fp [fp #f]
                                       #:oledger [oledger #f]
                                       #:pathable? [pathable? #f]
                                       #:max-x [max-x 192.0]
                                       #:max-y [max-y 192.0])
  (define tag (uh-tag u))
  (cond
    [(<= tag 0) #f]
    [else
     (define tgt-xy (resolve-unit-active-move-target u fp oledger))
     (define wcd (uh-weapon-cd-frames u))
     (cond
       [(or (not tgt-xy) (fl> wcd 0.05)) ; physics: >0.05f active weapon cooldown means unit is shooting, not stuck
        (hash-remove! progress-ht tag)
        #f]
       [else
        (define-values (ux uy) (uh-xy u 0.0 0.0))
        (define tx (car tgt-xy))
        (define ty (cdr tgt-xy))
        (cond
          [(fl<= (dist2d ux uy tx ty) KINEMATIC-WATCHDOG-TARGET-MIN-DIST)
           (hash-remove! progress-ht tag)
           #f]
          [else
           (define prev0 (hash-ref progress-ht tag #f))
           (define prev
             (and (vector? prev0)
                  (= (vector-length prev0) 4)
                  (>= frame (vector-ref prev0 2))
                  prev0))
           (cond
             [(not prev)
              (hash-set! progress-ht tag (vector ux uy frame 1))
              #f]
             [else
              (define ax (to-fl (vector-ref prev 0) ux))
              (define ay (to-fl (vector-ref prev 1) uy))
              (define since-f (vector-ref prev 2))
              (define rot-idx (vector-ref prev 3))
              (cond
                [(fl>= (dist2d ux uy ax ay) KINEMATIC-WATCHDOG-MIN-PROGRESS-TILES)
                 (hash-set! progress-ht tag (vector ux uy frame 1))
                 #f]
                [(< (- frame since-f) KINEMATIC-WATCHDOG-STUCK-FRAMES)
                 #f]
                [else
                 (define bypass-res
                   (compute-kinematic-bypass-point ux uy tx ty rot-idx
                                                   #:unit u
                                                   #:fp fp
                                                   #:pathable? pathable?
                                                   #:max-x max-x
                                                   #:max-y max-y))
                 (define bx (first bypass-res))
                 (define by (second bypass-res))
                 (define used-rot (third bypass-res))
                 (hash-set! progress-ht tag (vector ux uy frame (next-kinematic-rot-idx used-rot)))
                 (cons bx by)])])])])]))

;; Resolve actual map home, natural, and enemy base vectors from frame-perception
;; (falling back to map-opposite reflection rather than hardcoded (160, 160)).
(define (resolve-map-home-and-enemy-xy fp)
  (define raw-ally-ths
    (if fp
        (append (frame-perception-ally-completed-ths fp)
                (frame-perception-ally-ths fp))
        '()))
  (define th-pts
    (for/fold ([acc '()]) ([th (in-list raw-ally-ths)])
      (define bh (if (fp-entry? th) (fp-entry-unit th) th))
      (if (not (hash? bh))
          acc
          (let-values ([(bx by) (uh-xy bh SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-HOME-BASE-Y)])
            (if (for/or ([p (in-list acc)])
                  (fl< (dist2d bx by (car p) (cdr p)) 4.0)) ; physics: 4.0t TownHall dedup radius
                acc
                (cons (cons bx by) acc))))))
  (define-values (home-x home-y)
    (if (null? th-pts)
        (values SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-HOME-BASE-Y)
        (let ([main-pt (argmax (lambda (p) (dist2d (car p) (cdr p) 98.0 98.0)) th-pts)]) ; physics: corner Main farthest from 98,98 center
          (values (car main-pt) (cdr main-pt)))))
  (define-values (enemy-x enemy-y)
    (cond
      [(not fp)
       (values (clamp-map-xy (fl- 196.0 home-x)) ; physics: 196t map-center reflection
               (clamp-map-xy (fl- 196.0 home-y)))]
      [else
       (define eg (frame-perception-enemy-all-grid fp))
       (define ev (spatial-grid-entries eg))
       (define en-cnt (spatial-grid-count eg))
       (define-values (eth-x eth-y eth-d eb-x eb-y eb-d)
         (for/fold ([tx #f] [ty #f] [td -1.0]
                    [bx #f] [by #f] [bd -1.0])
                   ([i (in-range en-cnt)])
           (define ee (vector-ref ev i))
           (cond
             [(not (fp-entry-bldg? ee))
              (values tx ty td bx by bd)]
             [else
              (define esym (fp-entry-sym ee))
              (define ex0 (fp-entry-x ee))
              (define ey0 (fp-entry-y ee))
              (define d0 (dist2d home-x home-y ex0 ey0))
              (define is-th?
                (memq esym '(nexus command-center orbital-command planetary-fortress
                             hatchery lair hive command-center-flying orbital-command-flying)))
              (values (if (and is-th? (fl> d0 td)) ex0 tx)
                      (if (and is-th? (fl> d0 td)) ey0 ty)
                      (if (and is-th? (fl> d0 td)) d0 td)
                      (if (fl> d0 bd) ex0 bx)
                      (if (fl> d0 bd) ey0 by)
                      (if (fl> d0 bd) d0 bd))])))
       (void eth-d eb-d)
       (cond
         [eth-x (values eth-x eth-y)]
         [eb-x (values eb-x eb-y)]
         [else
          (values (clamp-map-xy (fl- 196.0 home-x)) ; physics: 196t map-opposite reflection fallback
                  (clamp-map-xy (fl- 196.0 home-y)))])]))
  (define other-ths
    (filter (lambda (p) (fl> (dist2d home-x home-y (car p) (cdr p)) 6.0)) th-pts)) ; physics: >6.0t distinct expansion
  (define-values (nat-x nat-y)
    (if (pair? other-ths)
        (let ([np (argmin (lambda (p) (dist2d home-x home-y (car p) (cdr p))) other-ths)])
          (values (car np) (cdr np)))
        (let* ([dx (fl- enemy-x home-x)]
               [dy (fl- enemy-y home-y)]
               [d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
          (values (clamp-map-xy (fl+ home-x (fl* 14.0 (fl/ dx d)))) ; physics: 14.0t nominal natural projection
                  (clamp-map-xy (fl+ home-y (fl* 14.0 (fl/ dy d))))))))
  (values home-x home-y nat-x nat-y enemy-x enemy-y))

(define (pure-non-straggler-caster-sym? sym)
  (not (not (memq sym
                  '(ghost high-templar infestor infestor-burrowed viper raven
                    oracle sentry disruptor disruptor-phased adept-phase-shift
                    medivac warp-prism warp-prism-phasing queen queen-burrowed
                    swarm-host swarm-host-mp swarm-host-burrowed
                    overlord overlord-transport overseer overseer-siege-mode
                    observer observer-siege-mode)))))

(define (infer-enemy-nova-axis enemy-units dis-tr ucx ucy map-home-x map-home-y)
  (define-values (best-eu _bd)
    (for/fold ([be #f] [bd 999.0]) ([eu (in-list enemy-units)] #:when (hash? eu))
      (define esym (uh-sym eu))
      (define utid (or (hash-ref eu 'unit_type #f) (hash-ref eu 'unit-type 0)))
      (if (or (memq esym '(disruptor-phased disruptor)) (memv utid '(733 694)))
          (let-values ([(ex ey) (uh-xy eu ucx ucy)])
            (define d (dist2d ucx ucy ex ey))
            (define eff-d (if (or (eq? esym 'disruptor-phased) (equal? utid 733)) (fl- d 50.0) d))
            (if (fl< eff-d bd) (values eu eff-d) (values be bd)))
          (values be bd))))
  (cond
    [(not best-eu)
     (define dx (fl- ucx map-home-x))
     (define dy (fl- ucy map-home-y))
     (define dm (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
     (values ucx ucy (fl/ dx dm) (fl/ dy dm) #f)]
    [else
     (define-values (nx ny) (uh-xy best-eu ucx ucy))
     (define ntag (uh-tag best-eu))
     (define is-nova?
       (or (eq? (uh-sym best-eu) 'disruptor-phased)
           (equal? (or (hash-ref best-eu 'unit_type #f) (hash-ref best-eu 'unit-type 0)) 733)))
     (define-values (tvx tvy has-tv?)
       (if (and dis-tr (> ntag 0)) (disruptor-tracker-nova-velocity dis-tr ntag) (values 0.0 0.0 #f)))
     (define evx (if has-tv? tvx (to-fl (hash-ref best-eu 'vx 0.0) 0.0)))
     (define evy (if has-tv? tvy (to-fl (hash-ref best-eu 'vy 0.0) 0.0)))
     (define em2 (fl+ (fl* evx evx) (fl* evy evy)))
     (cond
       [(fl> em2 0.0025)
        (define em (flsqrt em2))
        (values nx ny (fl/ evx em) (fl/ evy em) is-nova?)]
       [else
        (define dx (fl- ucx nx))
        (define dy (fl- ucy ny))
        (define dm (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))
        (if (fl> dm 0.05)
            (values nx ny (fl/ dx dm) (fl/ dy dm) is-nova?)
            (let* ([hx (fl- nx map-home-x)]
                   [hy (fl- ny map-home-y)]
                   [hm (flmax 1.0 (flsqrt (fl+ (fl* hx hx) (fl* hy hy))))])
              (values nx ny (fl/ hx hm) (fl/ hy hm) is-nova?)))])]))

(define (emit-anti-nova-2wing-scatter! scatter-entries enemy-units dis-tr onscreen-units
                                       acted-tags support-set live-combat map-home-x map-home-y
                                       clamp-d-vp budget rem-batches-fn emit-batch! owner-sid-for)
  (when (and (> (rem-batches-fn) 0) (pair? scatter-entries))
    (define fn-s (exact->inexact (length scatter-entries)))
    (define-values (usx usy)
      (for/fold ([sx 0.0] [sy 0.0]) ([e (in-list scatter-entries)])
        (define-values (ux uy) (uh-xy (second e) (third e) (fourth e)))
        (values (fl+ sx ux) (fl+ sy uy))))
    (define ucx (fl/ usx fn-s))
    (define ucy (fl/ usy fn-s))
    (define-values (nx ny ax-x ax-y live-nova?)
      (infer-enemy-nova-axis enemy-units dis-tr ucx ucy map-home-x map-home-y))
    (define px (fl- 0.0 ax-y))
    (define py ax-x)
    (define-values (raw-left raw-right min-lat max-lat)
      (for/fold ([ls '()] [rs '()] [mn +inf.0] [mx -inf.0]) ([e (in-list scatter-entries)])
        (define-values (ux uy) (uh-xy (second e) ucx ucy))
        (define u-lat (fl+ (fl* (fl- ux nx) px) (fl* (fl- uy ny) py)))
        (define m-lat (fl+ (fl* (fl- (third e) nx) px) (fl* (fl- (fourth e) ny) py)))
        (values (if (fl>= m-lat 0.0) (cons e ls) ls)
                (if (fl< m-lat 0.0) (cons e rs) rs)
                (flmin mn u-lat) (flmax mx u-lat))))
    (define-values (left-es right-es)
      (if (and (>= (length scatter-entries) 8) ; pro-data: >=8 dodging units split into 2 >=4-tag wings
               (or (< (length raw-left) 4) (< (length raw-right) 4))
               (fl<= (fl- max-lat min-lat) 4.5)) ; physics: tight <=4.5t clump splits evenly left/right
          (let* ([sorted (sort scatter-entries fl>
                               #:key (lambda (e)
                                       (define-values (ux uy) (uh-xy (second e) ucx ucy))
                                       (fl+ (fl* (fl- ux nx) px) (fl* (fl- uy ny) py)
                                            (fl* 0.15 (fl+ (fl* (fl- (third e) nx) px) (fl* (fl- (fourth e) ny) py))))))]
                 [k (quotient (length sorted) 2)])
            (values (take sorted k) (drop sorted k)))
          (values (reverse raw-left) (reverse raw-right))))
    (define (wing-target es sign)
      (define base-x (fl+ nx (fl- (fl* (fl* 5.0 sign) px) (fl* 1.5 ax-x)))) ; physics: 5.0t lateral + 1.5t back
      (define base-y (fl+ ny (fl- (fl* (fl* 5.0 sign) py) (fl* 1.5 ax-y))))
      (if (null? es)
          (clamp-d-vp base-x base-y)
          (let* ([fn (exact->inexact (length es))]
                 [mx0 (fl/ (for/fold ([s 0.0]) ([e (in-list es)]) (fl+ s (third e))) fn)]
                 [my0 (fl/ (for/fold ([s 0.0]) ([e (in-list es)]) (fl+ s (fourth e))) fn)])
            (clamp-d-vp (fl* 0.5 (fl+ base-x mx0)) (fl* 0.5 (fl+ base-y my0))))))
    (define-values (lx ly) (wing-target left-es 1.0))
    (define-values (rx ry) (wing-target right-es -1.0))
    (cond
      [(and (>= (rem-batches-fn) 2)
            (>= (length left-es) 4) ; pro-data: >=4 tags per lateral dodge wing
            (>= (length right-es) 4)
            (point-in-budget-viewport? budget lx ly)
            (point-in-budget-viewport? budget rx ry))
       (define l-tags (map first left-es))
       (define r-tags (map first right-es))
       (emit-batch! (tactical-command-batch (owner-sid-for (car l-tags)) 'viewport-box #t
                                            'batch-move 'move l-tags 0 lx ly #f))
       (emit-batch! (tactical-command-batch (owner-sid-for (car r-tags)) 'viewport-box #t
                                            'batch-move 'move r-tags 0 rx ry #f))]
      [else
       (define use-left?
         (if (= (length left-es) (length right-es))
             (fl<= (dist2d lx ly map-home-x map-home-y) (dist2d rx ry map-home-x map-home-y))
             (> (length left-es) (length right-es))))
       (define sx* (if use-left? lx rx))
       (define sy* (if use-left? ly ry))
       (define base-tags (map first scatter-entries))
       (define has-non-caster?
         (for/or ([e (in-list scatter-entries)])
           (not (pure-non-straggler-caster-sym? (uh-sym (second e))))))
       (define padded-tags
         (if (or (< live-combat 8) (not has-non-caster?) (>= (length base-tags) 4))
             base-tags
             (for/fold ([ts base-tags]) ([u (in-list onscreen-units)])
               (define ut (uh-tag u))
               (if (and (< (length ts) 4)
                        (not (memv ut ts))
                        (not (hash-has-key? acted-tags ut))
                        (not (hash-has-key? support-set ut))
                        (not (hash-has-key? IMMOBILE-SIEGED-MODE-SYMS (uh-sym u)))
                        (or (fl> (uh-weapon-cd-frames u) 0.15) live-nova?)
                        (let-values ([(ux uy) (uh-xy u ucx ucy)])
                          (fl<= (dist2d ux uy ucx ucy) 8.0))) ; physics: 8.0t squadmate lateral join
                   (append ts (list ut))
                   ts))))
       (when (and (point-in-budget-viewport? budget sx* sy*)
                  (or (< live-combat 8) (not has-non-caster?) (>= (length padded-tags) 4)))
         (emit-batch!
          (tactical-command-batch (owner-sid-for (car padded-tags))
                                  (if (= (length padded-tags) 1) 'single-caster 'viewport-box) #t
                                  'batch-move 'move padded-tags 0 sx* sy* #f)))])))

(define (steer-active-adept-shades! live-shades cancelled? mode-ht-sp sstate local-enemy-entries
                                    map-home-x map-home-y map-enemy-x map-enemy-y
                                    budget clamp-vp-pt acted-tags rem-batches-fn emit-batch!)
  (when (and (not cancelled?)
             (not (eq? (hash-ref mode-ht-sp 'last-adept-shade-mode 'harass) 'defend))
             (> (rem-batches-fn) 0)
             (pair? live-shades))
    (define on-shades
      (filter (lambda (sv)
                (and (not (hash-has-key? acted-tags (vector-ref sv 0)))
                     (point-in-budget-viewport? budget (vector-ref sv 1) (vector-ref sv 2))))
              live-shades))
    (when (pair? on-shades)
      (define fn (exact->inexact (length on-shades)))
      (define shx (fl/ (for/fold ([s 0.0]) ([v (in-list on-shades)]) (fl+ s (vector-ref v 1))) fn))
      (define shy (fl/ (for/fold ([s 0.0]) ([v (in-list on-shades)]) (fl+ s (vector-ref v 2))) fn))
      (define sh-mode (hash-ref mode-ht-sp 'last-adept-shade-mode 'harass))
      (define escape? (or (eq? sh-mode 'escape) (eq? sstate 'retreat)))
      (define defend? (eq? sh-mode 'defend))
      (define near-raider
        (and defend?
             (for/fold ([be #f] [bd 999.0] #:result be) ([ee (in-list local-enemy-entries)])
               (define d0 (dist2d shx shy (fp-entry-x ee) (fp-entry-y ee)))
               (if (fl< d0 bd) (values ee d0) (values be bd)))))
      (define e-econ
        (and (not escape?)
             (not defend?)
             (for/or ([ee (in-list local-enemy-entries)])
               (and (memq (fp-entry-sym ee)
                          '(probe scv drone nexus command-center orbital-command
                            planetary-fortress hatchery lair hive))
                    ee))))
      (define rtx
        (cond [escape? map-home-x]
              [defend? (if near-raider (fp-entry-x near-raider) shx)]
              [e-econ (fp-entry-x e-econ)]
              [else map-enemy-x]))
      (define rty
        (cond [escape? map-home-y]
              [defend? (if near-raider (fp-entry-y near-raider) shy)]
              [e-econ (fp-entry-y e-econ)]
              [else map-enemy-y]))
      (define dx (fl- rtx shx))
      (define dy (fl- rty shy))
      (define d (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))
      (when (fl> d 1.5) ; physics: >1.5t deadband avoids redundant shade move spam
        (define step-d (flmin d 8.5)) ; physics: <=8.5t in-viewport shade steering step
        (define-values (stx sty)
          (clamp-vp-pt (fl+ shx (fl* step-d (fl/ dx d)))
                       (fl+ shy (fl* step-d (fl/ dy d)))))
        (define sh-tags (map (lambda (v) (vector-ref v 0)) on-shades))
        (emit-batch!
         (tactical-command-batch 'adept-shades
                                 (if (= (length sh-tags) 1) 'single-caster 'viewport-box) #t
                                 'batch-move 'move sh-tags 0 stx sty #f))))))

;; Enter a melee fight on the near side, where another defender can
;; shoot. The Adepts leaving their current positions cannot cover themselves.
(define (covered-shade-target fp enemies casters x y reach)
  (define leaving (map uh-tag casters))
  (for/fold ([best #f] [distance reach] [contact? #f] #:result best)
            ([e (in-list enemies)])
    (define d (dist2d x y (fp-entry-x e) (fp-entry-y e)))
    (define sym (fp-entry-sym e))
    (define touching? (and (<= d reach) (ling-at-damaged-building? fp e #:contact? #t)))
    (if (and (or (and touching? (not contact?))
                 (and (eq? touching? contact?)
                      (or (< d distance)
                          (and (= d distance) (or (not best) (< (fp-entry-tag e) (fp-entry-tag best)))))))
             (shade-raider? e)
             (<= (hash-ref (sc2-unit-combat-stats sym) 'ground-range) 1.5) ; physics: melee reach
             (zero? (hash-ref (sc2-unit-combat-stats sym) 'splash-radius))
             (ground-attacker-in-return-range? fp e leaving))
        (values e d touching?)
        (values best distance contact?))))

(define (plan-adept-shade-cast! fp sid sstate onscreen-units live-shades local-enemy-entries
                                mode-ht-sp frame map-home-x map-home-y map-enemy-x map-enemy-y
                                clamp-vp-pt acted-tags rem-batches-fn emit-batch!)
  (when (and (> (rem-batches-fn) 0) (null? live-shades))
    (define ready-adepts
      (filter (lambda (u)
                (define uid (uh-tag u))
                (and (> uid 0)
                     (eq? (uh-sym u) 'adept)
                     (not (hash-has-key? acted-tags uid))
                     (> (- frame (hash-ref mode-ht-sp (cons uid 'adept-shade) -9999)) 256))) ; physics: SC2 75689 still reports Phase Shift unavailable 256 loops after the order
              onscreen-units))
    (when (pair? ready-adepts)
      (define fn (exact->inexact (length ready-adepts)))
      (define-values (asx asy)
        (for/fold ([sx 0.0] [sy 0.0]) ([u (in-list ready-adepts)])
          (define-values (ux uy) (uh-xy u map-home-x map-home-y))
          (values (fl+ sx ux) (fl+ sy uy))))
      (define acx (fl/ asx fn))
      (define acy (fl/ asy fn))
      (define ally-val (flmax (fl* 125.0 fn) (ally-combat-val-near fp acx acy 15.0))) ; physics: 15.0t local friendly combat value
      (define-values (enemy-val _sdef) (enemy-combat-or-sdef-val-near fp acx acy 16.0)) ; physics: 16.0t local enemy threat value
      (define parity (if (fl<= enemy-val 0.0) 99.0 (fl/ ally-val enemy-val)))
      (define heavy-blockers
        (for/sum ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) acx acy 15.0))]) ; physics: 15.0t armored blocker scan
          (if (memq (fp-entry-sym ee)
                    '(colossus immortal siege-tank siege-tank-sieged archon
                      lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                      ultralisk thor thor-ap planetary-fortress))
              1 0)))
      (define hard-ban-heavy?
        (or (>= heavy-blockers 2) ; governor-param: >=2 heavy armored blockers ban forward shade
            (and (>= heavy-blockers 1) (fl>= enemy-val ally-val)))) ; governor-param: >=1.0x heavy armored army ban
      (define e-econ
        (for/or ([ee (in-list local-enemy-entries)])
          (and (memq (fp-entry-sym ee)
                     '(probe scv drone nexus command-center orbital-command
                       planetary-fortress hatchery lair hive))
               (fl<= (dist2d acx acy (fp-entry-x ee) (fp-entry-y ee)) 18.0) ; physics: 18.0t mineral-line bypass horizon
               ee)))
      (define any-armored-enemy?
        (for/or ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) acx acy 15.0))])
          (and (not (fp-entry-bldg? ee))
               (memq (fp-entry-sym ee)
                     '(stalker roach marauder cyclone immortal colossus siege-tank siege-tank-sieged
                       archon lurker lurker-mp lurker-burrowed lurker-mp-burrowed ultralisk thor thor-ap)))))
      (define pure-light-harass-bypass?
        (and (not any-armored-enemy?)
             (fl> enemy-val 0.0)
             (fl>= parity 0.75)
             (fl<= ally-val 625.0))) ; pro-data: <=5-Adept harass pack shades past pure light Zerglings/Marines
      (define defending-own-base?
        (or (eq? sid 'home-defense)
            (fl<= (dist2d acx acy map-home-x map-home-y) 36.0) ; physics: <=36.0t Main/Natural defense perimeter
            (for/or ([ae (in-list (fp-grid-query-radius (frame-perception-ally-all-grid fp) acx acy 22.0))]) ; physics: 22.0t friendly Nexus defense radius
              (and (fp-entry-bldg? ae) (eq? (fp-entry-sym ae) 'nexus)))))
      (define plan
        (cond
          ;; Home Defense Raider Pursuit: project 6.5t onto local raider inside own base (never toward enemy main!)
          [(and (not (eq? sstate 'retreat))
                defending-own-base?
                (not hard-ban-heavy?)
                (pair? local-enemy-entries))
           (define reach 6.5) ; physics: local raider pursuit shade
           (define ne (or (covered-shade-target fp local-enemy-entries ready-adepts acx acy reach)
                          (car local-enemy-entries)))
           (define dx (fl- (fp-entry-x ne) acx))
           (define dy (fl- (fp-entry-y ne) acy))
           (define d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
           (define-values (tx ty)
             (clamp-vp-pt (fl+ acx (fl* (flmin d reach) (fl/ dx d)))
                          (fl+ acy (fl* (flmin d reach) (fl/ dy d)))))
           ;; Apply the landing safety check before spending the cast and
           ;; taking the Adepts out of the squad's movement order.
           (define-values (_threat defenses) (enemy-combat-or-sdef-val-near fp tx ty 8.5)) ; physics: defensive shade landing range
           (and (< defenses 2) (list 'defend tx ty))]
          ;; Follow a retreat order even at parity with the defenders.
          [(and (not defending-own-base?)
                (fl> enemy-val 0.0)
                (or (eq? sstate 'retreat)
                    (fl< parity 0.75)) ; governor-param: <0.75 outnumbered escape threshold
                (fl> (dist2d acx acy map-home-x map-home-y) 14.0)) ; physics: >14.0t from home base
           (define dx (fl- map-home-x acx))
           (define dy (fl- map-home-y acy))
           (define d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
           (define-values (tx ty)
             (clamp-vp-pt (fl+ acx (fl* (flmin d 11.0) (fl/ dx d))) ; physics: 11.0t home escape shade
                          (fl+ acy (fl* (flmin d 11.0) (fl/ dy d)))))
           (list 'escape tx ty)]
          [(eq? sstate 'retreat) #f]
          ;; Mode B: 0.75 <= parity <= 1.25 (or pure-light harass pack) with < 2 heavy armored blockers
          [(and (not defending-own-base?)
                (not hard-ban-heavy?)
                (or (and (fl>= parity 0.75) (fl<= parity 1.25) (fl> enemy-val 0.0)) ; governor-param: 0.75..1.25 parity bypass window
                    pure-light-harass-bypass?
                    (and e-econ (fl<= enemy-val (fl* 1.25 ally-val)))))
           (define hx (if e-econ (fp-entry-x e-econ) map-enemy-x))
           (define hy (if e-econ (fp-entry-y e-econ) map-enemy-y))
           (define dx (fl- hx acx))
           (define dy (fl- hy acy))
           (define d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
           (define-values (tx ty)
             (clamp-vp-pt (fl+ acx (fl* (flmin d 8.0) (fl/ dx d))) ; physics: 8.0t mineral-line/bypass shade
                          (fl+ acy (fl* (flmin d 8.0) (fl/ dy d)))))
           (list 'harass tx ty)]
          [else #f]))
      (when plan
        (define mode (first plan))
        (define tx (second plan))
        (define ty (third plan))
        (define tags (map uh-tag ready-adepts))
        (when (emit-batch!
               (tactical-command-batch sid 'viewport-type-click #t
                                       'cast-point 'adept-phase-shift
                                       tags 0 tx ty #f))
          (hash-set! mode-ht-sp 'last-adept-shade-mode mode)
          (hash-set! mode-ht-sp 'last-adept-shade-cast-frame frame)
          (for ([uid (in-list tags)] #:when (hash-has-key? acted-tags uid))
            (hash-set! mode-ht-sp (cons uid 'adept-shade) frame)))))))

;; -----------------------------------------------------------------------------
;; 4. Focused On-Camera Squad Ability & Mode Pass
;; -----------------------------------------------------------------------------

(define PASS-0D-RANGED-THREAT-SYMS
  '(marine marauder ghost cyclone reaper siege-tank siege-tank-sieged thor thor-ap
    viking-fighter liberator-ag battlecruiser banshee hellion hellbat
    stalker blink-stalker adept sentry immortal colossus tempest carrier void-ray phoenix
    roach ravager hydralisk queen lurker lurker-mp lurker-burrowed lurker-mp-burrowed
    mutalisk corruptor brood-lord broodlord))

(define PASS-0D-LONG-RANGE-THREAT-SYMS
  '(tempest siege-tank siege-tank-sieged colossus stalker blink-stalker))

(define (pass-0d-offscreen-sentry-gs!
         fp claims squad-view budget frame cam-x cam-y effects
         resolved-batch-owner mode-ht0d acted-tags emit-batch! rem-off-fn)
  (define sid (squad-view-id squad-view))
  (define fix0d? (fairplay-tactical-budget-camera-fixated? budget))
  (define eg-all (frame-perception-enemy-all-grid fp))
  (define ag-all (frame-perception-ally-all-grid fp))
  (for ([ce (in-list (frame-perception-ally-spellcasters fp))] #:when (> (rem-off-fn) 0))
    (define su (if (fp-entry? ce) (fp-entry-unit ce) ce))
    (define cid (if (hash? su) (uh-tag su) 0))
    (when (and (> cid 0)
               (eq? (uh-sym su) 'sentry)
               (not (eq? (hash-ref su 'hallucination? (hash-ref su 'is-hallucination #f)) #t))
               (not (hash-has-key? acted-tags cid))
               (fl>= (to-fl (hash-ref su 'energy 0.0) 0.0) 75.0) ; physics: 75.0e Guardian Shield cost
               (not (eq? (resolved-batch-owner cid sid) 'recon-scout))
               (>= (- frame (hash-ref mode-ht0d (cons cid 'offscreen-gs-try) -9999)) 48)) ; pro-data: 48f GS retry debounce
      (define-values (sx0 sy0) (uh-xy su cam-x cam-y))
      (define in-cur-vp? (point-in-budget-viewport? budget sx0 sy0))
      (when (and (not in-cur-vp?)
                 (not (spell-point-claimed? claims 'guardian-shield sx0 sy0 4.5 frame))
                 (not (for/or ([eff (in-list effects)] #:when (hash? eff))
                        (and (eq? (or (hash-ref eff 'type #f) (hash-ref eff 'sym 'unknown)) 'guardian-shield)
                             (fl<= (dist2d sx0 sy0 (to-fl (hash-ref eff 'x sx0) sx0) (to-fl (hash-ref eff 'y sy0) sy0)) 4.5))))
                 (not (fp-grid-ormap-within ag-all sx0 sy0 4.5
                                            (lambda (ae _d2)
                                              (define au (fp-entry-unit ae))
                                              (and (hash? au) (memq 'guardian-shield (let ([b (hash-ref au 'buffs '())]) (if (list? b) b '())))))
                                            #:include-bldgs? #f))
                 (fp-grid-ormap-within ag-all sx0 sy0 5.0
                                       (lambda (ae _d2)
                                         (and (not (= (fp-entry-tag ae) cid)) (not (fp-entry-bldg? ae)) (fp-entry-combat? ae)))
                                       #:include-bldgs? #f))
        (define-values (r-cnt close-r? lr-cnt)
          (for/fold ([rc 0] [cr? #f] [lrc 0])
                    ([ee (in-list (fp-grid-query-radius eg-all sx0 sy0 13.5))]) ; physics: 13.5t pre-impact long-range Guardian Shield envelope
            (if (not (fp-entry-bldg? ee))
                (let* ([esym (fp-entry-sym ee)]
                       [d (dist2d sx0 sy0 (fp-entry-x ee) (fp-entry-y ee))]
                       [long-r? (and (memq esym PASS-0D-LONG-RANGE-THREAT-SYMS) #t)]
                       [std-r? (and (fl<= d 11.5) (memq esym PASS-0D-RANGED-THREAT-SYMS) #t)])
                  (values (if std-r? (+ rc 1) rc)
                          (or cr? (and std-r? (fl<= d 8.5)))
                          (if long-r? (+ lrc 1) lrc)))
                (values rc cr? lrc))))
        (when (or (>= r-cnt 2) (and (>= r-cnt 1) close-r?) (>= lr-cnt 1))
          (define osid (resolved-batch-owner cid sid))
          (when (emit-batch!
                 (tactical-command-batch osid 'control-group #f
                                         'batch-ability-no-target 'guardian-shield
                                         (list cid) 0 #f #f #f))
            (hash-set! mode-ht0d (cons cid 'offscreen-gs-try) frame)))))))

;; The tactical pass can reserve a Tank while a camera visit is pending.
;; Use the actual selection for both the retry timer and the siege dwell.
(define current-siege-requests (make-parameter #f))

(define (record-siege! modes tag frame route)
  (case route
    [(deploy remote-deploy)
     (hash-set! modes tag frame)
     (when (eq? route 'remote-deploy)
       (hash-set! modes (cons tag 'offscreen-siege-try) frame))
     (hash-set! modes (cons tag 'tank-last-contact-f) frame)]
    [(remote-exit)
     (hash-remove! modes (cons tag 'defense-recall-start))
     (hash-set! modes (cons tag 'offscreen-unroot-try) frame)]
    [(escape advance clear wave)
     (hash-set! modes tag frame)
     (unless (eq? route 'escape)
       (hash-remove! modes (cons tag 'tank-oor-since)))
     (when (memq route '(clear wave))
       (hash-remove! modes (cons tag 'tank-blind-nofire-since)))
     (when (eq? route 'wave)
       (hash-set! modes 'commit-oor-leapfrog-last-f frame))]
    [else (error 'record-siege! "unknown Tank transition ~a" route)]))

;; A Tank's observed mode determines the direction for this whole tick.
(define (request-tank-mode! modes tag frame route)
  (define pending (current-siege-requests))
  (if pending
      (hash-set! pending tag route)
      (record-siege! modes tag frame route)))

(define (request-siege! modes tag frame remote?)
  (request-tank-mode! modes tag frame (if remote? 'remote-deploy 'deploy)))

;; Cooldowns start on issued orders. Planning runs for the whole fleet
;; even when the governor can only select a subset of the transports.
(define (settle-transport-orders! st frame emitted-sigs)
  (define tracker (squad-ability-state-transport-tracker st))
  (for ([sig (in-hash-keys emitted-sigs)])
    (define ability (cdr sig))
    (cond
      [(= ability MEDIVAC-BOOST-ABILITY-ID)
       (transport-tracker-request-boost! tracker (car sig) frame)]
      [(or (= ability MEDIVAC-UNLOAD-ALL-AT-ABILITY-ID)
           (= ability WARP-PRISM-UNLOAD-ALL-AT-ABILITY-ID)
           (= ability OVERLORD-UNLOAD-ALL-AT-ABILITY-ID)
           (= ability UNLOAD-ALL-AT-ABILITY-ID))
       (transport-tracker-record-unload! tracker (car sig) frame)])))

(define (settle-siege-requests! pending modes frame emitted-sigs)
  (for ([(tag route) (in-hash pending)])
    (define ability (if (memq route '(deploy remote-deploy)) 388 390)) ; sc2-constant: Siege Mode and Unsiege
    (when (hash-has-key? emitted-sigs (cons tag ability))
      (record-siege! modes tag frame route)))
  (hash-clear! pending))

(define (pass-0d-offscreen-siege-and-mine!
         fp squad-view main-squad-view budget frame cam-x cam-y
         resolved-batch-owner mode-ht0d acted-tags emit-batch! rem-off-fn)
  (define sid (squad-view-id squad-view))
  (define sstate (squad-view-state squad-view))
  (define fix0d? (fairplay-tactical-budget-camera-fixated? budget))
  (define eg-all (frame-perception-enemy-all-grid fp))
  (define (retreating-osid? osid)
    (or (and (eq? osid sid) (eq? sstate 'retreat))
        (and (eq? osid 'main-army) main-squad-view (eq? (squad-view-state main-squad-view) 'retreat))))
  (define tank-cg-ht (make-hasheq))
  (define mine-cg-ht (make-hasheq))
  (for ([ae (in-list (frame-perception-ally-combat-units fp))])
    (define u (if (fp-entry? ae) (fp-entry-unit ae) ae))
    (define uid (if (hash? u) (uh-tag u) 0))
    (define usym (if (hash? u) (uh-sym u) 'unknown))
    (define osid0 (if (> uid 0) (resolved-batch-owner uid sid) sid))
    (when (and (> uid 0)
               (not (hash-has-key? acted-tags uid))
               (not (memq osid0 '(detectors-support recon-scout)))
               (not (retreating-osid? osid0))
               (>= (- frame (hash-ref mode-ht0d uid -9999)) SIEGE-REENTER-DWELL-MIN-FRAMES)
               (>= (- frame (hash-ref mode-ht0d (cons uid 'offscreen-unroot-try) -9999)) SIEGE-REENTER-DWELL-MIN-FRAMES))
      (define-values (ux uy) (uh-xy u cam-x cam-y))
      (when (not (and fix0d? (point-in-budget-viewport? budget ux uy)))
        (cond
          [(and (eq? usym 'siege-tank)
                (>= (- frame (hash-ref mode-ht0d (cons uid 'offscreen-siege-try) -9999)) 16)) ; physics: 16f off-screen retry cd
           (define-values (d-gnd has-e-siege?)
             (for/fold ([md 999.0] [hs? #f])
                       ([ee (in-list (fp-grid-query-radius eg-all ux uy SIEGE-PRE-SIEGE-LINE-RANGE))]) ; physics: 16.5t pre-siege Tank-line scan
               (define esym (fp-entry-sym ee))
               (if (and (not (fp-entry-air? ee))
                        (or (fp-entry-combat? ee)
                            (memq esym '(bunker photon-cannon spine-crawler planetary-fortress))))
                   (values (flmin md (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)))
                           (or hs? (memq esym '(siege-tank siege-tank-sieged lurker-burrowed lurker-mp-burrowed))))
                   (values md hs?))))
           (define off-max-r (if has-e-siege? SIEGE-PRE-SIEGE-LINE-RANGE SIEGE-ENGAGE-MAX-RANGE))
           (when (and (fl>= d-gnd SIEGE-ENGAGE-MIN-RANGE) (fl<= d-gnd off-max-r))
             (hash-set! tank-cg-ht osid0 (cons uid (hash-ref tank-cg-ht osid0 '()))))]
          [(and (eq? usym 'widow-mine)
                (not (eq? (hash-ref u 'burrowed #f) #t))
                (not (eq? (hash-ref u 'is-burrowed #f) #t))
                (>= (- frame (hash-ref mode-ht0d (cons uid 'offscreen-wm-burrow-try) -9999)) 16))
           (when (fp-grid-ormap-within eg-all ux uy 8.5 ; physics: 8.5t Widow Mine burrow threat horizon
                                       (lambda (ee _d2) (and (not (fp-entry-bldg? ee)) (fp-entry-combat? ee)))
                                       #:include-bldgs? #f)
             (hash-set! mine-cg-ht osid0 (cons uid (hash-ref mine-cg-ht osid0 '()))))]))))
  (for ([(tsid ttags) (in-hash tank-cg-ht)] #:when (> (rem-off-fn) 0))
    (when (emit-batch! (tactical-command-batch tsid 'control-group #f 'batch-ability-no-target 'siege-mode (reverse ttags) 0 #f #f #f))
      (for ([tid (in-list ttags)] #:when (hash-has-key? acted-tags tid))
        (request-siege! mode-ht0d tid frame #t))))
  (for ([(msid mtags) (in-hash mine-cg-ht)] #:when (> (rem-off-fn) 0))
    (when (emit-batch! (tactical-command-batch msid 'control-group #f 'batch-ability-no-target 'widow-mine-burrow (reverse mtags) 0 #f #f #f))
      (for ([mid (in-list mtags)] #:when (hash-has-key? acted-tags mid))
        (hash-set! mode-ht0d mid frame)
        (hash-set! mode-ht0d (cons mid 'offscreen-wm-burrow-try) frame)))))

(define (pass-0d-offscreen-overseer-changeling!
         fp claims squad-view budget frame cam-x cam-y
         resolved-batch-owner mode-ht0d acted-tags emit-batch! rem-off-fn)
  (when (> (rem-off-fn) 0)
    (define sid (squad-view-id squad-view))
    (define fix0d? (fairplay-tactical-budget-camera-fixated? budget))
    (define active-onscreen-sid (and fix0d? (fairplay-tactical-budget-focused-squad-id budget)))
    (define eg-all (frame-perception-enemy-all-grid fp))
    (define last-glob (hash-ref mode-ht0d 'offscreen-changeling-global-f -9999))
    (when (or (< frame last-glob) (>= (- frame last-glob) 336)) ; pro-data: 15.0s (336f) zero-camera-jump Changeling pacing
      (define seen-ov (make-hasheqv))
      (for ([de (in-list (append (frame-perception-ally-detectors fp)
                                 (frame-perception-ally-spellcasters fp)))]
            #:when (> (rem-off-fn) 0))
        (define ou (if (fp-entry? de) (fp-entry-unit de) de))
        (define oid (if (hash? ou) (uh-tag ou) 0))
        (define osid (if (> oid 0) (resolved-batch-owner oid sid) sid))
        (when (and (> oid 0)
                   (not (hash-has-key? seen-ov oid))
                   (not (hash-has-key? acted-tags oid))
                   (not (eq? osid 'recon-scout))
                   (not (and active-onscreen-sid (eq? osid active-onscreen-sid)))
                   (memq (uh-sym ou) '(overseer overseer-siege-mode))
                   (fl>= (to-fl (hash-ref ou 'energy 0.0) 0.0) 50.0)) ; physics: 50.0e Spawn Changeling (181) cost
          (hash-set! seen-ov oid #t)
          (define-values (ox0 oy0) (uh-xy ou cam-x cam-y))
          (define en0 (to-fl (hash-ref ou 'energy 0.0) 0.0))
          (define on-fix-vp? (and fix0d? (point-in-budget-viewport? budget ox0 oy0)))
          (define hold-for-contam?
            (and (fl>= en0 100.0)
                 (fp-grid-ormap-within eg-all ox0 oy0 16.0
                                       (lambda (ee _d2) (and (not (fp-entry-bldg? ee)) (fp-entry-combat? ee)))
                                       #:include-bldgs? #f)))
          (when (and (not on-fix-vp?)
                     (not hold-for-contam?)
                     (= (spell-unit-claim-count claims 'spawn-changeling oid frame) 0))
            (when (and (spell-claim-unit?! claims 'spawn-changeling oid frame 336 #:caster-tag oid)
                       (emit-batch!
                        (tactical-command-batch osid 'control-group #f
                                                'batch-ability-no-target 'spawn-changeling
                                                (list oid) 0 #f #f #f)))
              (hash-set! mode-ht0d 'offscreen-changeling-global-f frame))))))))

(define (sync-remembered-enemy-combat-pts! mode-ht fp frame)
  ;; W53-P1-4: Skip redundant same-frame same-fp re-sync and skip sight-clear queries on freshly observed buckets.
  (define prev-sync (hash-ref mode-ht 'remembered-enemy-combat-sync #f))
  (unless (and (pair? prev-sync) (= (car prev-sync) frame) (eq? (cdr prev-sync) fp))
    (hash-set! mode-ht 'remembered-enemy-combat-sync (cons frame fp))
    (define rem-ht (hash-ref! mode-ht 'remembered-enemy-combat-pts make-hash))
    (define eg (frame-perception-enemy-all-grid fp))
    (define ag (frame-perception-ally-all-grid fp))
    (define ev (spatial-grid-entries eg))
    (for ([i (in-range (spatial-grid-count eg))])
      (define ee (vector-ref ev i))
      (when (and (not (fp-entry-bldg? ee))
                 (fp-entry-combat? ee)
                 (let ([uh (fp-entry-unit ee)])
                   (not (and (hash? uh)
                             (or (eq? (hash-ref uh 'hallucination? (hash-ref uh 'is-hallucination #f)) #t)
                                 (eq? (hash-ref uh 'snapshot? #f) #t)
                                 (eqv? (hash-ref uh 'display-type 1) 2))))) ; physics: 2 = fog snapshot
                 (not (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed larva egg))))
        (define ex0 (fp-entry-x ee))
        (define ey0 (fp-entry-y ee))
        (define bkey (cons (exact-round (fl/ ex0 2.0)) ; physics: 2.0t spatial bucket for remembered enemy combat
                           (exact-round (fl/ ey0 2.0))))
        (hash-set! rem-ht bkey (vector ex0 ey0 frame))))
    (for ([bkey (in-list (hash-keys rem-ht))])
      (define rec (hash-ref rem-ht bkey #f))
      (when (vector? rec)
        (define lf (vector-ref rec 2))
        (unless (= lf frame)
          (define rx (vector-ref rec 0))
          (define ry (vector-ref rec 1))
          (when (or (< frame lf)
                    (> (- frame lf) SIEGE-REMEMBERED-ENEMY-TTL-FRAMES)
                    (and (fp-grid-ormap-within ag rx ry 8.5 (lambda (_ae _d2) #t)) ; physics: <=8.5t allied sight clears empty memory bucket
                         (not (fp-grid-ormap-within eg rx ry 2.5 (lambda (_ee _d2) #t))))) ; physics: 2.5t cleared bucket tolerance
            (hash-remove! rem-ht bkey)))))))

(define (enemy-combat-within-r-or-mem15? mode-ht fp frame ux uy radius
                                         [known-enemy-pts '()]
                                         [owm-stale-sec -1.0])
  (or (fp-grid-ormap-within (frame-perception-enemy-all-grid fp) ux uy radius
                            (lambda (ee _d2) (real-enemy-combat-fp-entry? ee))
                            #:include-bldgs? #f)
      (let ([rem-ht (hash-ref mode-ht 'remembered-enemy-combat-pts #f)])
        (and (hash? rem-ht)
             (for/or ([rec (in-hash-values rem-ht)])
               (and (vector? rec)
                    (>= frame (vector-ref rec 2))
                    (<= (- frame (vector-ref rec 2)) SIEGE-REMEMBERED-ENEMY-TTL-FRAMES)
                    (fl<= (dist2d ux uy (vector-ref rec 0) (vector-ref rec 1))
                          radius)))))
      (and (fl>= owm-stale-sec 0.0)
           (fl<= owm-stale-sec 15.0) ; physics: <=15.0s OWM enemy combat memory window
           (pair? known-enemy-pts)
           (for/or ([pt (in-list known-enemy-pts)])
             (and (pair? pt) (real? (car pt)) (real? (cdr pt))
                  (fl<= (dist2d ux uy (to-fl (car pt) -999.0) (to-fl (cdr pt) -999.0))
                        radius))))))

(define (collect-remembered-enemy-combat-pts mode-ht frame [known-enemy-pts '()] [owm-stale-sec -1.0])
  (define rem-ht (hash-ref mode-ht 'remembered-enemy-combat-pts #f))
  (define mem-pts
    (if (hash? rem-ht)
        (for/fold ([acc '()]) ([rec (in-hash-values rem-ht)])
          (if (and (vector? rec)
                   (>= frame (vector-ref rec 2))
                   (<= (- frame (vector-ref rec 2)) SIEGE-REMEMBERED-ENEMY-TTL-FRAMES))
              (cons (cons (vector-ref rec 0) (vector-ref rec 1)) acc)
              acc))
        '()))
  (if (and (fl>= owm-stale-sec 0.0) (fl<= owm-stale-sec 15.0) (pair? known-enemy-pts)) ; physics: <=15.0s OWM enemy combat memory window
      (for/fold ([acc mem-pts]) ([pt (in-list known-enemy-pts)])
        (if (and (pair? pt) (real? (car pt)) (real? (cdr pt)))
            (cons (cons (to-fl (car pt) 0.0) (to-fl (cdr pt) 0.0)) acc)
            acc))
      mem-pts))

(define (enemy-combat-within-22t-or-mem15? mode-ht fp frame ux uy
                                           [known-enemy-pts '()]
                                           [owm-stale-sec -1.0])
  (enemy-combat-within-r-or-mem15? mode-ht fp frame ux uy SIEGE-THREAT-HOLD-RADIUS-TILES
                                   known-enemy-pts owm-stale-sec))

(define (widow-mine-358f-dwell-ok? mode-ht sw-ht uid frame [m-trk #f])
  (define last-burrow-f
    (max (if (hash? mode-ht) (hash-ref mode-ht uid -9999) -9999)
         (if (hash? sw-ht) (hash-ref sw-ht uid -9999) -9999)
         (if (hash? mode-ht) (hash-ref mode-ht (cons uid 'offscreen-wm-burrow-try) -9999) -9999)))
  (and (or (< last-burrow-f 0)
           (< frame last-burrow-f)
           (>= (- frame last-burrow-f) WIDOW-MINE-DWELL-MIN-FRAMES))
       (or (not (unit-mode-tracker? m-trk))
           (>= (unit-mode-tracker-widow-mine-dwell-elapsed m-trk uid frame)
               WIDOW-MINE-DWELL-MIN-FRAMES))))

;; W61-P1-3B & W63-P1-4: Gate reloading Widow Mine unburrow strictly on >12.0t enemy combat clearance
;; OR narrow emergency survival (reloading AND either hp-ratio < 0.25 or explicit detection + taking damage).
(define WIDOW-MINE-DETECTOR-SYMS
  '(observer observer-siege-mode overseer overseer-siege-mode
    raven missile-turret photon-cannon spore-crawler))

(define (widow-mine-detected-and-damaged? u fp ux uy [enemy-units '()])
  (and (hash? u)
       (let* ([hp (to-fl (or (hash-ref u 'hp #f) (hash-ref u 'health #f) 90.0) 90.0)]
              [mhp (flmax 1.0 (to-fl (or (hash-ref u 'max-hp #f) (hash-ref u 'health-max #f) 90.0) 90.0))])
         (fl< hp (fl- mhp 0.5))) ; physics: hp < max-hp confirms taking damage while burrowed
       (let ([buffs (let ([v (hash-ref u 'buffs '())]) (if (list? v) v '()))])
         (or (eq? (hash-ref u 'is-detected? #f) #t)
             (eq? (hash-ref u 'detected? #f) #t)
             (eqv? (hash-ref u 'cloak 0) 2) ; physics: SC2 CloakState 2 CloakedDetected
             (eqv? (hash-ref u 'cloak-state 0) 2) ; physics: SC2 CloakState 2 CloakedDetected
             (memq 'oracle-revelation buffs)
             (memq 'revelation buffs)
             (memv 49 buffs) ; physics: SC2 buff 49 OracleRevelation
             (and (frame-perception? fp)
                  (fp-grid-ormap-within (frame-perception-enemy-all-grid fp) ux uy 11.0 ; physics: 11.0t detector sight radius
                                        (lambda (ee _d2) (memq (fp-entry-sym ee) WIDOW-MINE-DETECTOR-SYMS))))
             (for/or ([eu (in-list enemy-units)])
               (and (hash? eu)
                    (memq (uh-sym eu) WIDOW-MINE-DETECTOR-SYMS)
                    (let-values ([(ex0 ey0) (uh-xy eu ux uy)])
                      (fl<= (dist2d ux uy ex0 ey0) 11.0)))))))) ; physics: 11.0t enemy detector radius

;; W63-P1-4: Narrow early (<358f) emergency survival exception: weapon already on cooldown AND
;; either hp-ratio < 0.25 or enemy detection is actively killing the burrowed mine.
(define (widow-mine-emergency-survival-unburrow? u fp ux uy [enemy-units '()])
  (and (hash? u)
       (widow-mine-reloading? u)
       (or (let* ([hp (to-fl (or (hash-ref u 'hp #f) (hash-ref u 'health #f) 90.0) 90.0)]
                  [mhp (flmax 1.0 (to-fl (or (hash-ref u 'max-hp #f) (hash-ref u 'health-max #f) 90.0) 90.0))])
             (fl< (fl/ hp mhp) WIDOW-MINE-EMERGENCY-UNBURROW-HP-FRAC))
           (widow-mine-detected-and-damaged? u fp ux uy enemy-units))))

(define (widow-mine-reload-unburrow-safe? mode-ht fp frame u ux uy
                                          [enemy-units '()]
                                          [known-enemy-pts '()]
                                          [owm-stale-sec -1.0])
  (or (widow-mine-emergency-survival-unburrow? u fp ux uy enemy-units)
      (and (not (and (frame-perception? fp)
                     (enemy-combat-within-r-or-mem15? mode-ht fp frame ux uy
                                                      WIDOW-MINE-RELOAD-CLEAR-RADIUS-TILES
                                                      known-enemy-pts owm-stale-sec)))
           (for/and ([eu (in-list enemy-units)])
             (or (not (hash? eu))
                 (eq? (hash-ref eu 'is-structure? (hash-ref eu 'is-structure #f)) #t)
                 (memq (uh-sym eu) '(scv probe drone drone-burrowed mule larva egg
                                     overlord overlord-transport observer observer-siege-mode
                                     overseer overseer-siege-mode))
                 (let-values ([(ex0 ey0) (uh-xy eu ux uy)])
                   (fl> (dist2d ux uy ex0 ey0) WIDOW-MINE-RELOAD-CLEAR-RADIUS-TILES))))))) ; physics: >12.0t enemy combat clear

(define (tank-siege-403f-dwell-ok? mode-ht sw-ht tid frame)
  (define last-siege-f
    (max (hash-ref mode-ht tid -9999)
         (if (hash? sw-ht) (hash-ref sw-ht tid -9999) -9999)
         (hash-ref mode-ht (cons tid 'offscreen-siege-try) -9999)))
  (or (< last-siege-f 0)
      (< frame last-siege-f)
      (>= (- frame last-siege-f) SIEGE-CONTACT-HOLD-DWELL-FRAMES)))

(define (pass-0d-any-real-enemy-within? fp ux uy radius)
  (for/or ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) ux uy radius))])
    (define euh (fp-entry-unit ee))
    (and (not (memq (fp-entry-sym ee) '(larva egg)))
         (not (and (hash? euh)
                   (or (eqv? (hash-ref euh 'alliance #f) 3) ; physics: SC2 neutral alliance 3
                       (eq? (hash-ref euh 'alliance #f) 'neutral)
                       (eq? (hash-ref euh 'destructible? #f) #t)))))))

;; W62-P0-3B (#5187701): True staggered leapfrog keeps >=60% of the Tank line sieged (<=40% simultaneous unsieges).
;; For a 2-Tank pair, 1 Tank stays sieged (50%) so 1-by-1 leapfrogging still works.
(define (tank-staggered-cover-slots total-tanks sieged-tanks)
  (cond
    [(<= total-tanks 1) 1]
    [(= total-tanks 2) (max 0 (- sieged-tanks 1))]
    [else
     (define min-sieged (exact-ceiling (* SIEGE-LEAPFROG-MIN-COVER-FRAC (exact->inexact total-tanks))))
     (define max-wave (max 1 (exact-floor (* SIEGE-LEAPFROG-MAX-UNSIEGE-FRAC (exact->inexact total-tanks)))))
     (min max-wave (max 0 (- sieged-tanks min-sieged)))]))

;; W62-P0-3B (#5187701): Require live allied ground screen >=0.70x nearby enemy ground value within 14.0t
;; before unsieging Siege Tanks forward toward enemy ground combat (<24.0t).
(define (tank-line-forward-unsiege-screen-ok? fp tanks lfx lfy cam-x cam-y)
  (cond
    [(or (not (frame-perception? fp)) (null? tanks)) #t]
    [else
     (define nf (exact->inexact (length tanks)))
     (define-values (sx sy lead-x lead-y _ld)
       (for/fold ([ax 0.0] [ay 0.0] [lx cam-x] [ly cam-y] [ld 1e9]) ([tu (in-list tanks)]) ; physics: 1e9 sentinel distance
         (define-values (ux uy) (uh-xy tu cam-x cam-y))
         (define d (dist2d ux uy lfx lfy))
         (if (fl< d ld)
             (values (fl+ ax ux) (fl+ ay uy) ux uy d)
             (values (fl+ ax ux) (fl+ ay uy) lx ly ld))))
     (define tk-cx (fl/ sx nf))
     (define tk-cy (fl/ sy nf))
     (define span (flmin 6.0 (dist2d tk-cx tk-cy lead-x lead-y))) ; physics: <=6.0t Tank line half-span offset
     (define ally-screen-val
       (for/fold ([av 0.0])
                 ([ae (in-list (fp-grid-query-radius (frame-perception-ally-ground-grid fp)
                                                     tk-cx tk-cy
                                                     (fl+ SIEGE-FORWARD-UNSIEGE-SCREEN-RADIUS span)
                                                     #:include-bldgs? #f))])
         (define d-min (flmin (dist2d tk-cx tk-cy (fp-entry-x ae) (fp-entry-y ae))
                              (dist2d lead-x lead-y (fp-entry-x ae) (fp-entry-y ae))))
         (if (and (fl<= d-min SIEGE-FORWARD-UNSIEGE-SCREEN-RADIUS)
                  (not (fp-entry-air? ae))
                  (not (fp-entry-bldg? ae))
                  (fp-entry-combat? ae)
                  (not (fp-entry-true-worker? ae))
                  (not (memq (fp-entry-sym ae) '(siege-tank siege-tank-sieged))))
             (fl+ av (fp-entry-val ae))
             av)))
     (define-values (e-14-val e-mob-24-val)
       (for/fold ([v14 0.0] [v24 0.0])
                 ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-ground-grid fp)
                                                     tk-cx tk-cy
                                                     (fl+ SIEGE-FORWARD-UNSIEGE-ENEMY-HORIZON span)
                                                     #:include-bldgs? #f))])
         (if (and (not (fp-entry-air? ee))
                  (not (fp-entry-bldg? ee))
                  (fp-entry-combat? ee)
                  (not (fp-entry-true-worker? ee))
                  (enemy-hash-live-visible? (fp-entry-unit ee)))
             (let ([d-min (flmin (dist2d tk-cx tk-cy (fp-entry-x ee) (fp-entry-y ee))
                                 (dist2d lead-x lead-y (fp-entry-x ee) (fp-entry-y ee)))]
                   [ev (fp-entry-val ee)])
               (values (if (fl<= d-min SIEGE-FORWARD-UNSIEGE-SCREEN-RADIUS) (fl+ v14 ev) v14)
                       (if (and (fl< d-min SIEGE-FORWARD-UNSIEGE-ENEMY-HORIZON)
                                (not (memq (fp-entry-sym ee) '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed))))
                           (fl+ v24 ev)
                           v24)))
             (values v14 v24))))
     (define req-e-val (flmax e-14-val e-mob-24-val))
     (or (fl< req-e-val SIEGE-FORWARD-UNSIEGE-MIN-ENEMY-VAL)
         (fl>= ally-screen-val (fl* SIEGE-FORWARD-UNSIEGE-SCREEN-RATIO req-e-val)))]))

;; Packing up stops the gun before the Tank can move. Keep covering the
;; retreat under direct fire while the gun can still hit the attacker.
(define (tank-exchanging-fire? fp x y)
  (define gun (lookup-sim-unit-profile 'siege-tank-sieged))
  (define reach (effective-weapon-range gun #f '()))
  (fp-grid-ormap-within
   (frame-perception-enemy-ground-grid fp) x y SIEGE-THREAT-HOLD-RADIUS-TILES
   (lambda (e d2)
     (define target (fp-entry-unit e))
     (define sym (fp-entry-sym e))
     (and (fl> d2 (fl* 2.2 2.2)) ; physics: exclude the same blind spot as the overrun check
          (real-enemy-combat-fp-entry? e)
          (enemy-hash-live-visible? target)
          (not (eqv? (hash-ref target 'cloak #f) 1)) ; sc2-constant: undetected
          (not (hash-ref target 'is-shimmer? #f))
          (weapon-in-reach? gun sym #f d2 reach 0.0)
          (let ([attacker (lookup-sim-unit-profile sym)])
            (weapon-in-reach? attacker 'siege-tank-sieged #f d2
                              (effective-weapon-range attacker #f '()) 0.0))))
   #:include-bldgs? #f))

(define (lurker-weapon-range seismic?)
  (if seismic? LURKER-BURROW-UPGRADED-RANGE 8.0)) ; physics: base Lurker spine reach

;; A retreat can move the camera to the escorts while a newly burrowed
;; Lurker is still covering them. Allow an immediate exit from danger.
(define (lurker-covering-retreat? fp u x y reach effects)
  (and (fl> (uh-hp-frac u) EMERGENCY-SAVE-EHP-FRAC)
       (fp-grid-ormap-within
        (frame-perception-enemy-ground-grid fp) x y reach
        (lambda (e _d2)
          (define target (fp-entry-unit e))
          (and (real-enemy-combat-fp-entry? e)
               (enemy-hash-live-visible? target)
               (not (eqv? (hash-ref target 'cloak #f) 1)) ; sc2-constant: undetected
               (not (hash-ref target 'is-shimmer? #f)))))
       (not (for/or ([eff (in-list effects)] #:when (hash? eff))
              (define kind (live-hazard-type eff))
              (and kind (not (hash-ref AIR-ONLY-HAZARD-SYMS kind #f))
                   (fl<= (dist2d x y (to-fl (hash-ref eff 'x #f) x) (to-fl (hash-ref eff 'y #f) y))
                         (fl+ (unit-collision-radius 'lurker) (live-hazard-radius eff kind))))))
       ;; Purification Nova travels as a unit and can hit either player.
       (not (for/or ([grid (in-list (list (frame-perception-enemy-all-grid fp)
                                          (frame-perception-ally-all-grid fp)))])
              (fp-grid-ormap-within grid x y 2.2 ; physics: Nova blast and dodge margin
                                    (lambda (e _) (disruptor-phased-fp-entry? e)))))))

(define LURKER-UNBURROW-CLEARANCE 16.0) ; physics: Lurker reach plus safety margin
(define OFFSCREEN-UNROOT-RETRY 16) ; governor-param: off-screen retry cadence in loops
(define (stalled-lurker-recall? st u frame)
  ;; A submitted hotkey is not proof the unit was bound. Look for a
  ;; continuous run of attempts while perception still sees a rooted unit.
  (and (squad-ability-state? st) (lurker-burrowed-pred? u)
       (let* ([ht (squad-ability-state-mode-last-frame-ht st)]
              [uid (uh-tag u)]
              [start (hash-ref ht (cons uid 'defense-recall-start) #f)]
              [last (hash-ref ht (cons uid 'offscreen-unroot-try) #f)])
         (and start last (<= 0 (- frame last) OFFSCREEN-UNROOT-RETRY)
              (>= (- last start) (* 2 OFFSCREEN-UNROOT-RETRY))))))
(define (lurker-burrowed-pred? u)
  (or (memq (uh-sym u) '(lurker-burrowed lurker-mp-burrowed))
      (and (memq (uh-sym u) '(lurker lurker-mp))
           (zerg-unit-burrowed? u 'lurker-burrowed))))

(define (pass-0d-offscreen-unroot!
         fp squad-view budget frame cam-x cam-y map-home-x map-home-y map-enemy-x map-enemy-y
         push-target-xy breach-target-xy known-enemy-pts owner-lookup mode-ht0d sw-ht0d acted-tags emit-batch! rem-off-fn
         lurker-reach effects [owm-stale-sec -1.0] [m-trk0d #f])
  (define sid (squad-view-id squad-view))
  (define sstate (squad-view-state squad-view))
  (define scx (squad-view-centroid-x squad-view))
  (define scy (squad-view-centroid-y squad-view))
  (define fix0d? (fairplay-tactical-budget-camera-fixated? budget))
  (define (in-main? uid)
    (if owner-lookup
        (eq? (owner-lookup uid) 'main-army)
        (and (eq? sid 'main-army)
             (or (null? (squad-view-unit-tags squad-view))
                 (not (not (memv uid (squad-view-unit-tags squad-view))))))))
  (define-values (gx gy)
    (cond
      [(and (eq? sid 'main-army) (eq? sstate 'retreat)) (values map-home-x map-home-y)]
      [(and (pair? push-target-xy) (real? (car push-target-xy)) (real? (cdr push-target-xy)))
       (values (to-fl (car push-target-xy) map-enemy-x) (to-fl (cdr push-target-xy) map-enemy-y))]
      [(and (pair? known-enemy-pts) (pair? (car known-enemy-pts)))
       (values (to-fl (caar known-enemy-pts) map-enemy-x) (to-fl (cdar known-enemy-pts) map-enemy-y))]
      [else (values map-enemy-x map-enemy-y)]))
  (define (nearby-escort? x y)
    (fp-grid-ormap-within
     (frame-perception-ally-all-grid fp) x y lurker-reach
     (lambda (e _)
       (and (fp-entry-combat? e) (not (fp-entry-air? e))
            (in-main? (fp-entry-tag e))
            (not (lurker-burrowed-pred? (fp-entry-unit e)))
            (fl> (sim-unit-profile-speed (lookup-sim-unit-profile (fp-entry-sym e))) 0.0)))
     #:include-bldgs? #f))
  (define (last-mode-frame uid)
    (max (hash-ref mode-ht0d uid -9999)
         (hash-ref sw-ht0d uid -9999)
         (hash-ref mode-ht0d (cons uid 'offscreen-siege-try) -9999)
         (hash-ref mode-ht0d (cons uid 'offscreen-wm-burrow-try) -9999)
         (hash-ref mode-ht0d (cons uid 'offscreen-burrow-try) -9999)))
  (define (retry-ready? uid)
    (>= (- frame (hash-ref mode-ht0d (cons uid 'offscreen-unroot-try) -9999)) OFFSCREEN-UNROOT-RETRY))
  (define (emit-unroot! owner ab tags)
    (when (and (pair? tags)
               (emit-batch! (tactical-command-batch owner 'control-group #f
                                                    'batch-ability-no-target ab tags 0 #f #f #f)))
      (for ([uid (in-list tags)] #:when (hash-has-key? acted-tags uid))
        (cond
          [(eq? ab 'unsiege) (request-tank-mode! mode-ht0d uid frame 'remote-exit)]
          [else
           (define k (cons uid 'offscreen-unroot-try))
           (define start (cons uid 'defense-recall-start))
           (cond
             [(not (eq? owner 'home-defense)) (hash-remove! mode-ht0d start)]
             [(or (not (hash-has-key? mode-ht0d start))
                  (> (- frame (hash-ref mode-ht0d k -9999)) (* 2 OFFSCREEN-UNROOT-RETRY)))
              (hash-set! mode-ht0d start frame)])
           (hash-set! mode-ht0d k frame)]))))
  ;; A reassigned defender has no main-army vanguard to follow. Release
  ;; idle Lurkers only when both the breach and local contacts are distant.
  (define (recall? u uid)
    (and breach-target-xy (lurker-burrowed-pred? u)
         owner-lookup (eq? (owner-lookup uid) 'home-defense)
         (not (hash-has-key? acted-tags uid)) (retry-ready? uid)
         (let ([pf (last-mode-frame uid)])
           (or (< pf 0) (< frame pf) (>= (- frame pf) UNIT-MODE-MORPH-DWELL-MIN-FRAMES)))
         (let-values ([(ux uy) (uh-xy u cam-x cam-y)])
           (and (not (and fix0d? (point-in-budget-viewport? budget ux uy)))
                (fl> (dist2d ux uy (car breach-target-xy) (cdr breach-target-xy)) LURKER-UNBURROW-CLEARANCE)
                (not (pass-0d-any-real-enemy-within? fp ux uy LURKER-UNBURROW-CLEARANCE))))))
  (define-values (main-us recalled)
    (for/fold ([acc '()] [tags '()]) ([ae (in-list (frame-perception-ally-combat-units fp))])
      (define u (if (fp-entry? ae) (fp-entry-unit ae) ae))
      (define uid (if (hash? u) (uh-tag u) 0))
      (cond [(<= uid 0) (values acc tags)]
            [(in-main? uid) (values (cons u acc) tags)]
            [(recall? u uid) (values acc (cons uid tags))]
            [else (values acc tags)])))
  (emit-unroot! 'home-defense 'lurker-unburrow recalled)
  (sync-remembered-enemy-combat-pts! mode-ht0d fp frame)
  (when (pair? main-us)
    (define-values (vg-x vg-y vg-d)
      (for/fold ([bx (if (eq? sid 'main-army) scx #f)]
                 [by (if (eq? sid 'main-army) scy #f)]
                 [bd (if (eq? sid 'main-army) (dist2d scx scy gx gy) 1e9)]) ; physics: 1e9 sentinel distance
                ([u (in-list main-us)])
        (define-values (ux uy) (uh-xy u cam-x cam-y))
        (define dg (dist2d ux uy gx gy))
        (if (fl< dg bd) (values ux uy dg) (values bx by bd))))
    (when vg-x
      (define by-ab (make-hasheq))
      (for ([u (in-list main-us)])
        (define uid (uh-tag u))
        (define usym (uh-sym u))
        (define unroot-ab
          (cond [(eq? usym 'siege-tank-sieged) 'unsiege]
                [(eq? usym 'liberator-ag) 'morph-liberator-aa]
                [(lurker-burrowed-pred? u) 'lurker-unburrow]
                [(or (eq? usym 'widow-mine-burrowed)
                     (and (eq? usym 'widow-mine)
                          (or (eq? (hash-ref u 'burrowed #f) #t) (eq? (hash-ref u 'is-burrowed #f) #t))))
                 'widow-mine-unburrow]
                [else #f]))
        (define pf (last-mode-frame uid))
        (define-values (ux uy) (uh-xy u cam-x cam-y))
        (define retreating-main? (and (eq? sid 'main-army) (eq? sstate 'retreat)))
        (define wm-reloading? (and (eq? unroot-ab 'widow-mine-unburrow) (widow-mine-reloading? u)))
        (define wm-reload-safe?
          (and wm-reloading?
               (widow-mine-reload-unburrow-safe? mode-ht0d fp frame u ux uy '() known-enemy-pts owm-stale-sec)))
        (define wm-enemy-18?
          (and (eq? unroot-ab 'widow-mine-unburrow)
               (enemy-combat-within-r-or-mem15? mode-ht0d fp frame ux uy
                                                WIDOW-MINE-THREAT-HOLD-RADIUS-TILES
                                                known-enemy-pts owm-stale-sec)))
        (define wm-enemy-20?
          (and (eq? unroot-ab 'widow-mine-unburrow)
               (or wm-enemy-18?
                   (enemy-combat-within-r-or-mem15? mode-ht0d fp frame ux uy
                                                    WIDOW-MINE-UNBURROW-CLEAR-RADIUS-TILES
                                                    known-enemy-pts owm-stale-sec))))
        (define wm-dwell-358-ok?
          (and (eq? unroot-ab 'widow-mine-unburrow)
               (widow-mine-358f-dwell-ok? mode-ht0d sw-ht0d uid frame m-trk0d)))
        (define wm-emergency-escape?
          (and (eq? unroot-ab 'widow-mine-unburrow)
               (widow-mine-emergency-survival-unburrow? u fp ux uy '())))
        ;; W56-P1-5A, W61-P1-3B & W63-P1-4: Enforce >=358f burrow dwell unconditionally across ALL
        ;; tactical states (attack, defend, push, stage, commit, rally, reposition, retreat).
        ;; Permit <358f early unburrow SOLELY for genuine emergency survival (weapon already on
        ;; cooldown AND either hp-ratio < 0.25 or enemy detection actively killing the mine).
        (define hold-wm-burrowed?
          (and (eq? unroot-ab 'widow-mine-unburrow)
               (not wm-emergency-escape?)
               (or (not wm-dwell-358-ok?)
                   (and wm-reloading? (not wm-reload-safe?))
                   (and (not wm-reloading?) wm-enemy-20?))))
        (define vis-enemy-combat-22?
          (and (eq? unroot-ab 'unsiege)
               (fp-grid-ormap-within (frame-perception-enemy-all-grid fp) ux uy SIEGE-THREAT-HOLD-RADIUS-TILES
                                     (lambda (ee _d2) (and (not (fp-entry-bldg? ee)) (fp-entry-combat? ee)))
                                     #:include-bldgs? #f)))
        (define enemy-combat-22?
          (and (eq? unroot-ab 'unsiege)
               (or vis-enemy-combat-22?
                   (enemy-combat-within-22t-or-mem15? mode-ht0d fp frame ux uy known-enemy-pts owm-stale-sec))))
        (when (and (eq? unroot-ab 'unsiege)
                   (or vis-enemy-combat-22? (fl> (uh-weapon-cd-frames u) 0.05))) ; physics: only live visible threat / active cannon cd refreshes contact timer
          (hash-set! mode-ht0d (cons uid 'tank-last-contact-f) frame))
        (define melee-overrun?
          (and (eq? unroot-ab 'unsiege)
               (fp-grid-ormap-within (frame-perception-enemy-all-grid fp) ux uy 2.2 ; physics: <=2.2t inside SiegeTank 2.0t blind spot
                                     (lambda (ee _d2)
                                       (and (not (fp-entry-air? ee)) (not (fp-entry-bldg? ee)) (fp-entry-combat? ee)))
                                     #:include-bldgs? #f)))
        (define last-contact-f (hash-ref mode-ht0d (cons uid 'tank-last-contact-f) -9999))
        (define recent-contact-18s?
          (and (>= last-contact-f 0) (>= frame last-contact-f)
               (< (- frame last-contact-f) SIEGE-CONTACT-HOLD-DWELL-FRAMES)))
        ;; W52-P0-3: Strict 403f (18s) minimum siege dwell before ANY non-emergency unsiege
        ;; whenever an enemy combat unit (visible or <=15s remembered) is within <=22.0t!
        (define tank-403-blocked?
          (and (eq? unroot-ab 'unsiege)
               (not melee-overrun?)
               enemy-combat-22?
               (not (tank-siege-403f-dwell-ok? mode-ht0d sw-ht0d uid frame))))
        (define hold-tank-sieged?
          (or tank-403-blocked?
              (and (eq? unroot-ab 'unsiege)
                   (if retreating-main?
                       (and vis-enemy-combat-22? (tank-exchanging-fire? fp ux uy))
                       (and (not melee-overrun?) (or enemy-combat-22? recent-contact-18s?))))))
        (when (and unroot-ab
                   (not (hash-has-key? acted-tags uid))
                   (not hold-tank-sieged?)
                   (not hold-wm-burrowed?)
                   (not (and retreating-main? (eq? unroot-ab 'lurker-unburrow)
                             ;; With no burrow history, leave the last remote order
                             ;; for moving the escorts while this gun is covering them.
                             (or (and (< pf 0) (= (rem-off-fn) 1) (nearby-escort? ux uy))
                                 (and (<= 0 pf frame)
                                      (< (- frame pf) UNIT-MODE-MORPH-DWELL-MIN-FRAMES)))
                             (lurker-covering-retreat? fp u ux uy lurker-reach effects)))
                   (or melee-overrun?
                       wm-emergency-escape?
                       (and wm-dwell-358-ok? wm-reload-safe?)
                       (and retreating-main? (not (eq? unroot-ab 'widow-mine-unburrow)))
                       (< pf 0)
                       (< frame pf)
                       (>= (- frame pf) UNIT-MODE-MORPH-DWELL-MIN-FRAMES))
                   (retry-ready? uid))
          (when (and (not (and fix0d? (point-in-budget-viewport? budget ux uy)))
                     (or melee-overrun?
                         wm-emergency-escape?
                         (and wm-dwell-358-ok? wm-reload-safe?)
                         (and retreating-main? (not (eq? unroot-ab 'widow-mine-unburrow)))
                         (and (fl> (dist2d ux uy vg-x vg-y) 20.0) ; physics: >20.0t stranded behind advancing squad vanguard
                              (fl> (dist2d ux uy gx gy) vg-d)
                              (not (pass-0d-any-real-enemy-within? fp ux uy
                                                                   (if (eq? unroot-ab 'widow-mine-unburrow)
                                                                       WIDOW-MINE-UNBURROW-CLEAR-RADIUS-TILES
                                                                       15.0)))))) ; physics: 15.0t / 20.0t zero-enemy unroot clearance
            (hash-set! by-ab unroot-ab (cons uid (hash-ref by-ab unroot-ab '()))))))
      (define main-tanks
        (for/list ([u (in-list main-us)] #:when (memq (uh-sym u) '(siege-tank siege-tank-sieged))) u))
      (define total-main-tanks (length main-tanks))
      (define sieged-main-tanks
        (for/fold ([c 0]) ([u (in-list main-tanks)])
          (if (eq? (uh-sym u) 'siege-tank-sieged) (+ c 1) c)))
      (define offscreen-cover-slots-60 (tank-staggered-cover-slots total-main-tanks sieged-main-tanks))
      (define any-enemy-combat-22-main?
        (or (enemy-combat-within-22t-or-mem15? mode-ht0d fp frame scx scy known-enemy-pts)
            (for/or ([u (in-list main-tanks)] #:when (eq? (uh-sym u) 'siege-tank-sieged))
              (let-values ([(ux uy) (uh-xy u cam-x cam-y)])
                (enemy-combat-within-22t-or-mem15? mode-ht0d fp frame ux uy known-enemy-pts)))))
      (define offscreen-screen-ok?
        (or (and (eq? sid 'main-army) (eq? sstate 'retreat))
            (tank-line-forward-unsiege-screen-ok? fp main-tanks gx gy cam-x cam-y)))
      (for ([ab (in-list '(unsiege morph-liberator-aa lurker-unburrow widow-mine-unburrow))]
            #:when (and (> (rem-off-fn) 0) (pair? (hash-ref by-ab ab '()))))
        (define raw-tags (reverse (hash-ref by-ab ab '())))
        ;; W62-P0-3B: Require >=0.70x ground screen & >=60% sieged Tank cover (<=40% rearmost unsiege)!
        (define tags
          (cond
            [(and (eq? ab 'unsiege)
                  (>= total-main-tanks 2)
                  (or any-enemy-combat-22-main? (not (and (eq? sid 'main-army) (eq? sstate 'retreat)))))
             (cond
               [(and any-enemy-combat-22-main? (not offscreen-screen-ok?)) '()]
               [(<= offscreen-cover-slots-60 0) '()]
               [else
                (define rear-tags
                  (sort raw-tags >
                        #:key (lambda (tid)
                                (define tu (fp-ally-unit-by-tag fp tid))
                                (if tu
                                    (let-values ([(ux uy) (uh-xy tu cam-x cam-y)]) (dist2d ux uy gx gy))
                                    0.0))))
                (take rear-tags (min offscreen-cover-slots-60 (length rear-tags)))])]
            [else raw-tags]))
        (emit-unroot! 'main-army ab tags)))))

(define (compute-main-army-nonprism-centroid fp squad-view main-squad-view owner-lookup cam-x cam-y)
  (define msv
    (or main-squad-view
        (and (eq? (squad-view-id squad-view) 'main-army) squad-view)))
  (define mstate (if msv (squad-view-state msv) 'stage))
  (define cand-units
    (cond
      [(and msv (pair? (squad-view-unit-tags msv)))
       (for/fold ([acc '()]) ([t (in-list (squad-view-unit-tags msv))])
         (define u (and fp (fp-ally-unit-by-tag fp t)))
         (if (and (hash? u) (not (memq (uh-sym u) '(warp-prism warp-prism-phasing))))
             (cons u acc)
             acc))]
      [(and fp owner-lookup)
       (for/fold ([acc '()]) ([ae (in-list (frame-perception-ally-combat-units fp))])
         (define u (if (fp-entry? ae) (fp-entry-unit ae) ae))
         (define uid (if (hash? u) (uh-tag u) 0))
         (if (and (> uid 0)
                  (eq? (owner-lookup uid) 'main-army)
                  (not (memq (uh-sym u) '(warp-prism warp-prism-phasing))))
             (cons u acc)
             acc))]
      [else '()]))
  (cond
    [(pair? cand-units)
     (define n (exact->inexact (length cand-units)))
     (define-values (sx sy)
       (for/fold ([ax 0.0] [ay 0.0]) ([u (in-list cand-units)])
         (define-values (ux uy) (uh-xy u cam-x cam-y))
         (values (fl+ ax ux) (fl+ ay uy))))
     (values #t mstate (fl/ sx n) (fl/ sy n))]
    [msv
     (values #t mstate (squad-view-centroid-x msv) (squad-view-centroid-y msv))]
    [else
     (values #f 'regroup 0.0 0.0)]))

(define (main-army-escort-prism-should-phase?
         fp trx try has-main? mstate mcx mcy map-home-x map-home-y map-enemy-x map-enemy-y push-target-xy)
  (and has-main?
       (memq mstate '(stage commit))
       (fl> (dist2d mcx mcy map-home-x map-home-y) 24.0) ; physics: >24.0t forward battlefield outside own Main
       (let ([d-main (dist2d trx try mcx mcy)])
         (and (fl>= d-main 5.0) ; physics: >=5.0t behind main-army centroid
              (fl<= d-main 9.0))) ; physics: <=9.0t behind main-army centroid
       (not (fp-enemy-aa-within? fp trx try 10.0)) ; physics: >10.0t clear of enemy anti-air danger
       (let* ([ne (and fp (fp-grid-nearest (frame-perception-enemy-all-grid fp) mcx mcy 28.0))] ; physics: 28.0t local enemy axis scan
              [ox (cond [ne (fp-entry-x ne)]
                        [(and (pair? push-target-xy) (real? (car push-target-xy)))
                         (to-fl (car push-target-xy) map-enemy-x)]
                        [else map-enemy-x])]
              [oy (cond [ne (fp-entry-y ne)]
                        [(and (pair? push-target-xy) (real? (cdr push-target-xy)))
                         (to-fl (cdr push-target-xy) map-enemy-y)]
                        [else map-enemy-y])]
              [fdx (fl- ox mcx)]
              [fdy (fl- oy mcy)]
              [fd (flmax 1.0 (flsqrt (fl+ (fl* fdx fdx) (fl* fdy fdy))))]
              [hdx (fl- map-home-x mcx)]
              [hdy (fl- map-home-y mcy)]
              [hd (flmax 1.0 (flsqrt (fl+ (fl* hdx hdx) (fl* hdy hdy))))]
              [proj-e (fl+ (fl* (fl- trx mcx) (fl/ fdx fd)) (fl* (fl- try mcy) (fl/ fdy fd)))]
              [proj-h (fl+ (fl* (fl- trx mcx) (fl/ hdx hd)) (fl* (fl- try mcy) (fl/ hdy hd)))])
         (and (fl<= proj-e 1.5) ; physics: never phase >1.5t in front of main-army toward enemy
              (or (fl<= proj-e -1.5) (fl>= proj-h 1.5)))))) ; physics: >=1.5t rear/homeward side of main-army centroid

(define (main-army-escort-prism-should-unphase? fp trx try has-main? mcx mcy)
  (or (fp-enemy-aa-within? fp trx try 8.5) ; physics: <=8.5t enemy anti-air closes on phased escort Prism
      (and has-main?
           (fl> (dist2d trx try mcx mcy) 14.0) ; physics: escort follows the advancing army
           ;; Breaking the field cancels unfinished reinforcements. Check
           ;; the live field on both camera paths, even when the previous
           ;; batch finished and another Warp Gate has just started.
           (not (fp-grid-ormap-within
                 (frame-perception-ally-ground-grid fp) trx try 3.75 ; physics: Prism power radius
                 (lambda (e _d2)
                   (and (not (fp-entry-ready-ally? e))
                        (not (fp-entry-hallucination? e))
                        (memq (fp-entry-sym e)
                              '(zealot stalker adept sentry high-templar dark-templar)))))))))

(define (pass-0d-offscreen-prism-phase!
         fp squad-view main-squad-view budget frame cam-x cam-y map-home-x map-home-y map-enemy-x map-enemy-y
         push-target-xy harass-anchor-xy owner-lookup resolved-batch-owner mode-ht0d sw-ht0d acted-tags emit-batch! rem-off-fn)
  (define sid (squad-view-id squad-view))
  (define scx (squad-view-centroid-x squad-view))
  (define scy (squad-view-centroid-y squad-view))
  (define fix0d? (fairplay-tactical-budget-camera-fixated? budget))
  (define raw-anchors
    (cond [(and (pair? harass-anchor-xy) (real? (car harass-anchor-xy)) (real? (cdr harass-anchor-xy)))
           (list (cons (to-fl (car harass-anchor-xy) -999.0) (to-fl (cdr harass-anchor-xy) -999.0)))] ; physics: -999 sentinel
          [(list? harass-anchor-xy)
           (for/fold ([acc '()]) ([p (in-list harass-anchor-xy)])
             (if (and (pair? p) (real? (car p)) (real? (cdr p)))
                 (cons (cons (to-fl (car p) -999.0) (to-fl (cdr p) -999.0)) acc) ; physics: -999 sentinel
                 acc))]
          [else '()]))
  (define-values (has-main0d? mstate0d mcx0d mcy0d)
    (compute-main-army-nonprism-centroid fp squad-view main-squad-view owner-lookup cam-x cam-y))
  (for ([te (in-list (frame-perception-ally-transports fp))] #:when (> (rem-off-fn) 0))
    (define tr-u (if (fp-entry? te) (fp-entry-unit te) te))
    (define tr-id (if (hash? tr-u) (uh-tag tr-u) 0))
    (define tr-sym (if (hash? tr-u) (uh-sym tr-u) 'unknown))
    (define tr-sid (and (> tr-id 0) (resolved-batch-owner tr-id sid)))
    (define pf (max (hash-ref mode-ht0d tr-id -9999) (hash-ref sw-ht0d tr-id -9999)))
    (cond
      [(and (> tr-id 0)
            (eq? tr-sym 'warp-prism-phasing)
            (eq? tr-sid 'main-army)
            (not (hash-has-key? acted-tags tr-id))
            (>= (- frame (hash-ref mode-ht0d (cons tr-id 'offscreen-prism-try) -9999)) 16)) ; physics: 16f retry cd
       (define-values (trx try) (uh-xy tr-u cam-x cam-y))
       (define aa-danger? (fp-enemy-aa-within? fp trx try 8.5)) ; physics: <=8.5t urgent AA unphase bypasses dwell
        (when (and (not (and fix0d? (point-in-budget-viewport? budget trx try)))
                   (or aa-danger? (< pf 0) (< frame pf) (>= (- frame pf) 36)) ; physics: 36f min dwell when unphasing for >14t army march
                   (main-army-escort-prism-should-unphase? fp trx try has-main0d? mcx0d mcy0d))
          (when (emit-batch!
                 (tactical-command-batch tr-sid 'control-group #f
                                         'batch-ability-no-target 'morph-warp-prism-transport
                                         (list tr-id) 0 #f #f #f))
            (hash-set! mode-ht0d (cons tr-id 'offscreen-prism-try) frame)))]
      [(and (> tr-id 0)
            (eq? tr-sym 'warp-prism)
            (memq tr-sid '(harass-prong-a harass-prong-b main-army))
            (not (hash-has-key? acted-tags tr-id))
            (fl<= (+ (to-fl (hash-ref tr-u 'cargo-space-taken 0) 0.0)
                     (if (pair? (hash-ref tr-u 'passengers #f)) 1.0 0.0)) 0.0) ; physics: 0 cargo unloaded Prism
            (or (< pf 0) (< frame pf) (>= (- frame pf) UNIT-MODE-MORPH-DWELL-MIN-FRAMES))
            (>= (- frame (hash-ref mode-ht0d (cons tr-id 'offscreen-prism-try) -9999)) 16)) ; physics: 16f retry cd
        (define-values (trx try) (uh-xy tr-u cam-x cam-y))
        (define ready-to-phase?
          (if (eq? tr-sid 'main-army)
              (main-army-escort-prism-should-phase?
               fp trx try has-main0d? mstate0d mcx0d mcy0d
               map-home-x map-home-y map-enemy-x map-enemy-y push-target-xy)
              (let ([cand-anchors
                     (if (pair? raw-anchors)
                         raw-anchors
                         (append (if (and (pair? push-target-xy) (real? (car push-target-xy)) (real? (cdr push-target-xy)))
                                     (list (cons (to-fl (car push-target-xy) -999.0) (to-fl (cdr push-target-xy) -999.0))) '()) ; physics: -999 sentinel
                                 (if (and (memq sid '(harass-prong-a harass-prong-b))
                                          (null? (let ([v (hash-ref tr-u 'orders '())]) (if (list? v) v '()))))
                                     (list (cons scx scy)) '())))])
                (and (for/or ([ap (in-list cand-anchors)])
                       (and (fl> (dist2d (car ap) (cdr ap) map-home-x map-home-y) 36.0) ; physics: >36.0t forward drop/warp anchor
                            (fl<= (dist2d trx try (car ap) (cdr ap)) 2.5))) ; physics: <=2.5t parked at drop/warp anchor
                     (not (fp-enemy-aa-within? fp trx try 10.0)))))) ; physics: 10.0t zero-AA phasing clearance
        (when (and (not (and fix0d? (point-in-budget-viewport? budget trx try)))
                   ready-to-phase?)
          (when (emit-batch!
                 (tactical-command-batch tr-sid 'control-group #f
                                         'batch-ability-no-target 'morph-warp-prism-phasing
                                         (list tr-id) 0 #f #f #f))
            (hash-set! mode-ht0d (cons tr-id 'offscreen-prism-try) frame)))]
      [else (void)])))

(define (extract-active-nuke-points effects nuke-points fallback-x fallback-y)
  (define raw-pts
    (append
     (for/fold ([acc '()]) ([p (in-list (if (list? nuke-points) nuke-points '()))])
       (cond
         [(and (pair? p) (real? (car p)) (real? (cdr p)))
          (cons (cons (to-fl (car p) fallback-x) (to-fl (cdr p) fallback-y)) acc)]
         [(and (hash? p) (real? (hash-ref p 'x #f)) (real? (hash-ref p 'y #f)))
          (cons (cons (to-fl (hash-ref p 'x 0.0) fallback-x)
                      (to-fl (hash-ref p 'y 0.0) fallback-y))
                acc)]
         [else acc]))
     (for/fold ([acc '()]) ([ef (in-list (if (list? effects) effects '()))] #:when (hash? ef))
       (define eid (hash-ref ef 'effect-id (hash-ref ef 'id 0)))
       (define esym (hash-ref ef 'type (hash-ref ef 'name 'none)))
       (if (or (eqv? eid 7) (memq esym '(nuke-persistent nuke))) ; physics: SC2 EffectId 7 = NukePersistent
           (let ([ex (hash-ref ef 'x #f)] [ey (hash-ref ef 'y #f)])
             (if (and (real? ex) (real? ey))
                 (cons (cons (to-fl ex fallback-x) (to-fl ey fallback-y)) acc)
                 acc))
           acc))))
  (reverse
   (for/fold ([uniq '()]) ([pt (in-list raw-pts)])
     (if (for/or ([u (in-list uniq)])
           (fl<= (dist2d (car pt) (cdr pt) (car u) (cdr u)) 0.5)) ; physics: 0.5t duplicate red-dot dedup
         uniq
         (cons pt uniq)))))

(define INTENTIONAL-TRANSPORT-PICKUP-REASONS
  '(cliff-ladder-load
    storm-bus-preload-ht
    storm-bus-post-storm-repickup
    mini-dropperlord-load-compact-cargo
    raid-evac-pickup
    archon-shield-regen-pickup
    warp-prism-weapon-backswing-pickup))

(define (step-pass-a0-transport-and-nydus!
         st fp squad-view main-squad-view budget oledger
         sid frame cam-x cam-y map-home-x map-home-y map-nat-x map-nat-y map-enemy-x map-enemy-y
         push-target-xy harass-anchor-xy drop-objective effects ally-all-g ally-all-v local-enemy-entries
         onscreen-units enemy-units enemy-bldgs live-combat
         owner-lookup owner-sid-for nearest-enemy-dist-to hostile-aoe-hazard-near-transport?
         acted-tags step-commanded-tags emit-batch! rem-batches-fn rem-off-batches-fn)
  (when (or (> (rem-batches-fn) 0) (> (rem-off-batches-fn) 0))
    (define mode-ht-a0 (squad-ability-state-mode-last-frame-ht st))
    (define cg-assigned-a0 (fairplay-tactical-budget-assigned-control-groups budget))
    (define (cg-bound-sid? tsid)
      (or (and (hash? cg-assigned-a0) (hash-has-key? cg-assigned-a0 tsid))
          (memq tsid '(harass-prong-a harass-prong-b detectors-support main-army home-defense))))
    (define raw-harass-anchors-a0
      (cond [(and (pair? harass-anchor-xy) (real? (car harass-anchor-xy)) (real? (cdr harass-anchor-xy)))
             (list (cons (to-fl (car harass-anchor-xy) -999.0) (to-fl (cdr harass-anchor-xy) -999.0)))] ; physics: -999 sentinel
            [(list? harass-anchor-xy)
             (for/fold ([acc '()]) ([p (in-list harass-anchor-xy)])
               (if (and (pair? p) (real? (car p)) (real? (cdr p)))
                   (cons (cons (to-fl (car p) -999.0) (to-fl (cdr p) -999.0)) acc) ; physics: -999 sentinel
                   acc))]
            [else '()]))
    (define (post-debounced-cam-req! key-id rsid rx ry sal urg? dwell cd-frames)
      (define prev-cf (hash-ref mode-ht-a0 key-id -9999))
      (when (>= (- frame prev-cf) cd-frames)
        (hash-set! mode-ht-a0 key-id frame)
        (hash-set! mode-ht-a0 'step-camera-requests
                   (cons (camera-salience-request rsid rx ry sal urg? dwell)
                         (hash-ref mode-ht-a0 'step-camera-requests '())))))
    ;; A0.1 On-Screen Counter-Drop Focus-Fire (`plan-counter-drop-defense`) on incoming loaded enemy drop ships
    (when (and (> (rem-batches-fn) 0) (pair? onscreen-units))
      (define enemy-drop-in-vp?
        (for/or ([ee (in-list local-enemy-entries)])
          (and (memq (fp-entry-sym ee) '(medivac warp-prism warp-prism-phasing overlord-transport))
               (point-in-budget-viewport? budget (fp-entry-x ee) (fp-entry-y ee)))))
      (when enemy-drop-in-vp?
        (define ally-th-hashes-a0
          (for/list ([th (in-list (append (frame-perception-ally-completed-ths fp)
                                          (frame-perception-ally-ths fp)))])
            (if (fp-entry? th) (fp-entry-unit th) th)))
        (when (pair? ally-th-hashes-a0)
          (define cdrop-pool
            (append ally-th-hashes-a0
                    (filter (lambda (u) (not (hash-has-key? acted-tags (uh-tag u)))) onscreen-units)))
          (define cdrop-enemies
            (for/list ([ee (in-list local-enemy-entries)]) (fp-entry-unit ee)))
          (define cdrop-plan
            (plan-counter-drop-defense cdrop-pool cdrop-enemies
                                       #:home-x map-home-x #:home-y map-home-y))
          (define cdrop-orders
            (if (counter-drop-plan? cdrop-plan)
                (counter-drop-plan-orders cdrop-plan)
                '()))
          (define ff-by-ship (make-hasheqv))
          (for ([co (in-list cdrop-orders)])
            (when (and (eq? (counter-drop-order-action co) 'attack-unit)
                       (memq (counter-drop-order-reason co)
                             '(aa-focus-loaded-drop-before-unload aa-focus-enemy-transport))
                       (> (counter-drop-order-target-tag co) 0)
                       (not (hash-has-key? acted-tags (counter-drop-order-unit-tag co))))
              (define ship-tag (counter-drop-order-target-tag co))
              (define ship-u (fp-enemy-unit-by-tag fp ship-tag))
              (define ship-loaded?
                (and (hash? ship-u)
                     (fl> (fl+ (to-fl (hash-ref ship-u 'cargo-space-taken 0) 0.0)
                               (if (pair? (hash-ref ship-u 'passengers #f)) 1.0 0.0))
                          0.0)))
              (when (and ship-loaded?
                         (let-values ([(sx0 sy0) (uh-xy ship-u cam-x cam-y)])
                           (unit-click-in-view? budget sx0 sy0)))
                (hash-set! ff-by-ship ship-tag
                           (cons (counter-drop-order-unit-tag co)
                                 (hash-ref ff-by-ship ship-tag '()))))))
          (for ([(ship-tag rev-shooters) (in-hash ff-by-ship)] #:when (> (rem-batches-fn) 0))
            (define shooters (remove-duplicates (reverse rev-shooters) =))
            (when (and (pair? shooters)
                       (or (< live-combat 8) (>= (length shooters) 4))) ; pro-data: >=4 focus-fire cohort when army>=8
              (emit-batch!
               (tactical-command-batch sid (if (= (length shooters) 1) 'single-caster 'viewport-box) #t
                                       'batch-attack-unit 'attack
                                       shooters ship-tag #f #f #f)))))))
    ;; A0.2 Fleet-Wide Transport Planner (`plan-transport-fleet-micro` + `plan-multi-angle-mini-overlord-drops`)
    (define seen-tr-a0 (make-hasheqv))
    (define fleet-tr-cands
      (if (null? (frame-perception-ally-transports fp))
          '()
          (for/fold ([acc '()])
                    ([raw-u (in-list (append onscreen-units
                                             (for/fold ([tacc '()]) ([te (in-list (frame-perception-ally-transports fp))])
                                               (define tu (if (fp-entry? te) (fp-entry-unit te) te))
                                               (define tid0 (if (hash? tu) (uh-tag tu) 0))
                                               (if (and (> tid0 0) (eq? (owner-sid-for tid0) sid))
                                                   (cons tu tacc)
                                                   tacc))))])
            (define tid (if (hash? raw-u) (uh-tag raw-u) 0))
            (cond
              [(or (<= tid 0)
                   (hash-has-key? seen-tr-a0 tid)
                   (hash-has-key? acted-tags tid)
                   (not (memq (uh-sym raw-u) '(warp-prism warp-prism-phasing medivac overlord-transport)))
                   (unit-channel-or-swing-locked? st oledger raw-u frame fp))
               acc]
              [else
               (hash-set! seen-tr-a0 tid #t)
               (cons raw-u acc)]))))
    (when (pair? fleet-tr-cands)
      (define-values (has-main-a0? mstate-a0 mcx-a0 mcy-a0)
        (compute-main-army-nonprism-centroid fp squad-view main-squad-view owner-lookup cam-x cam-y))
      (define query-centers-a0
        (for/fold ([pts (list (cons cam-x cam-y))]) ([tr-u (in-list fleet-tr-cands)])
          (define-values (tx0 ty0) (uh-xy tr-u cam-x cam-y))
          (if (for/or ([p (in-list pts)]) (fl<= (dist2d tx0 ty0 (car p) (cdr p)) 8.0)) ; physics: 8.0t query center dedup
              pts
              (cons (cons tx0 ty0) pts))))
      (define fleet-ally-seen (make-hasheqv))
      (define fleet-ally-hashes '())
      (define (add-fleet-ally! u)
        (when (hash? u)
          (define uid (uh-tag u))
          (when (and (> uid 0) (not (hash-has-key? fleet-ally-seen uid)))
            (hash-set! fleet-ally-seen uid #t)
            (set! fleet-ally-hashes (cons u fleet-ally-hashes)))))
      (for ([tr-u (in-list fleet-tr-cands)])
        (add-fleet-ally! tr-u))
      (for ([pt (in-list query-centers-a0)])
        (for ([ae (in-list (fp-grid-query-radius ally-all-g (car pt) (cdr pt) 20.0))]) ; physics: 20.0t transport local squad & spotter scan
          (add-fleet-ally! (fp-entry-unit ae))))
      (define fleet-enemy-seen (make-hasheqv))
      (define fleet-enemies-a0 '())
      (define (add-fleet-enemy! eu)
        (when (hash? eu)
          (define eid (uh-tag eu))
          (when (and (> eid 0) (not (hash-has-key? fleet-enemy-seen eid)))
            (hash-set! fleet-enemy-seen eid #t)
            (set! fleet-enemies-a0 (cons eu fleet-enemies-a0)))))
      (for ([pt (in-list query-centers-a0)])
        (for ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) (car pt) (cdr pt) 28.0))]) ; physics: 28.0t transport threat & cliff scan
          (add-fleet-enemy! (fp-entry-unit ee))))
      (define raid-goals
        (for/hasheqv ([u (in-list fleet-tr-cands)]
                      #:do [(define goal (and drop-objective (drop-objective u map-home-x map-home-y)))]
                      #:when goal)
          (values (uh-tag u) goal)))
      (define fleet-dirs
        (plan-transport-fleet-micro
         fleet-ally-hashes fleet-enemies-a0
         #:raid-goals raid-goals
         #:tracker (squad-ability-state-transport-tracker st)
         #:current-frame frame
         #:effects effects
         #:home-x map-home-x
         #:home-y map-home-y
         #:combat-supply (fp-ally-army-supply fp)
         #:enemy-buildings enemy-bldgs))
      (define fleet-dir-by-tag (make-hasheqv))
      (for ([fd (in-list fleet-dirs)])
        (define ftag (transport-directive-transport-tag fd))
        (when (and (> ftag 0) (not (hash-has-key? fleet-dir-by-tag ftag)))
          (hash-set! fleet-dir-by-tag ftag fd)))
      ;; Zerg Multi-Angle Mini-Dropperlord Drops (`plan-multi-angle-mini-overlord-drops`) for idle Dropperlords
      (when (and (eq? (frame-perception-race fp) 'Zerg)
                 (for/or ([tr-u (in-list fleet-tr-cands)])
                   (and (eq? (uh-sym tr-u) 'overlord-transport)
                        (not (hash-has-key? fleet-dir-by-tag (uh-tag tr-u))))))
        (define enemy-th-targets
          (let ([eb-ths
                 (for/fold ([acc '()]) ([eb (in-list enemy-bldgs)] #:when (hash? eb))
                   (if (memq (uh-sym eb) '(nexus command-center orbital-command planetary-fortress hatchery lair hive))
                       (let-values ([(bx0 by0) (uh-xy eb map-enemy-x map-enemy-y)])
                         (cons (cons bx0 by0) acc))
                       acc))])
            (if (pair? eb-ths) (reverse eb-ths) (list (cons map-enemy-x map-enemy-y)))))
        (define mini-dirs
          (plan-multi-angle-mini-overlord-drops
           fleet-ally-hashes fleet-enemies-a0
           #:home-x map-home-x
           #:home-y map-home-y
           #:enemy-targets enemy-th-targets
           #:tracker (squad-ability-state-transport-tracker st)
           #:current-frame frame))
        (for ([md (in-list mini-dirs)])
          (define mtag (transport-directive-transport-tag md))
          (when (and (> mtag 0) (not (hash-has-key? fleet-dir-by-tag mtag)))
            (hash-set! fleet-dir-by-tag mtag md))))
      (define hw-tr (flmax 5.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-w budget)) 1.5))) ; physics: 1.5t safe screen margin
      (define hh-tr (flmax 4.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-h budget)) 1.5))) ; physics: 1.5t safe screen margin
      (for ([tr-u (in-list (reverse fleet-tr-cands))]
            #:when (and (not (hash-has-key? acted-tags (uh-tag tr-u)))
                        (or (> (rem-batches-fn) 0) (> (rem-off-batches-fn) 0))))
        (define tr-id (uh-tag tr-u))
        (define tr-sym (uh-sym tr-u))
        (define tr-sid (owner-sid-for tr-id))
        (define-values (trx try) (uh-xy tr-u cam-x cam-y))
        (define tr-onscreen?
          (and (fairplay-tactical-budget-camera-fixated? budget)
               (point-in-budget-viewport? budget trx try)))
        (define tr-cg-ok? (cg-bound-sid? tr-sid))
        (define tr-hp (to-fl (hash-ref tr-u 'hp 80.0) 80.0))
        (define tr-mhp (flmax 1.0 (to-fl (hash-ref tr-u 'max-hp 80.0) 80.0)))
        (define tr-sh (to-fl (hash-ref tr-u 'shield 0.0) 0.0))
        (define tr-msh (flmax 0.0 (to-fl (hash-ref tr-u 'max-shield tr-sh) tr-sh)))
        (define tr-ehp-frac (fl/ (fl+ tr-hp tr-sh) (flmax 1.0 (fl+ tr-mhp tr-msh))))
        (cond
          [(and (eq? tr-sym 'warp-prism-phasing)
                (or (and (fl<= tr-ehp-frac 0.55) ; physics: <=55% EHP fragile phasing Warp Prism emergency unphase
                         (fl<= (nearest-enemy-dist-to trx try) 11.0)) ; physics: 11.0t local enemy threat radius
                    (and (eq? tr-sid 'main-army)
                         (main-army-escort-prism-should-unphase? fp trx try has-main-a0? mcx-a0 mcy-a0))))
           (cond
             [(and tr-onscreen? (> (rem-batches-fn) 0))
              (hash-set! mode-ht-a0 tr-id frame)
              (emit-batch!
               (tactical-command-batch tr-sid 'single-caster #t
                                       'batch-ability-no-target 'morph-warp-prism-transport
                                       (list tr-id) 0 #f #f #f))]
             [(and tr-cg-ok? (> (rem-off-batches-fn) 0))
              (hash-set! mode-ht-a0 tr-id frame)
              (emit-batch!
               (tactical-command-batch tr-sid 'control-group #f
                                       'batch-ability-no-target 'morph-warp-prism-transport
                                       (list tr-id) 0 #f #f #f))])]
          [else
           (define tr-cargo
             (+ (to-fl (hash-ref tr-u 'cargo-space-taken 0) 0.0)
                (let ([ps (hash-ref tr-u 'passengers #f)]) (if (pair? ps) 1.0 0.0))))
           (when (fl<= tr-cargo 0.0)
             (hash-remove! mode-ht-a0 (cons tr-id 'cargo-first-seen)))
           ;; The fleet already checked every ship, including an idle one.
           ;; Replanning here would lose its passenger claims and threat context.
           (define dir (hash-ref fleet-dir-by-tag tr-id #f))
           (define dkind (and dir (transport-directive-action dir)))
           (define dreason (and dir (transport-directive-reason dir)))
           (define drop-ab (transport-unload-ability-sym tr-sym))
           (cond
             ;; Emergency low-HP (<30%) or hostile AoE-hazard (<=4.0t) offset cargo dump (on-screen)
             [(and tr-onscreen?
                   (> (rem-batches-fn) 0)
                   (fl> tr-cargo 0.0)
                   (not (memq dkind '(transport-drop-point transport-drop-moving unload-at drop-moving)))
                   (or (fl<= tr-ehp-frac 0.30) ; physics: <=30% EHP critical loaded transport dump
                       (hostile-aoe-hazard-near-transport? trx try)))
              (define dx-h (fl- map-home-x trx))
              (define dy-h (fl- map-home-y try))
              (define d-h (flmax 1.0 (flsqrt (fl+ (fl* dx-h dx-h) (fl* dy-h dy-h)))))
              (define dtx (flmax (fl- cam-x hw-tr) (flmin (fl+ cam-x hw-tr) (fl+ trx (fl* 3.0 (fl/ dx-h d-h)))))) ; physics: 3.0t offset out of AoE
              (define dty (flmax (fl- cam-y hh-tr) (flmin (fl+ cam-y hh-tr) (fl+ try (fl* 3.0 (fl/ dy-h dy-h))))))
              (when (point-in-budget-viewport? budget dtx dty)
                (emit-batch!
                 (tactical-command-batch tr-sid 'single-caster #t
                                         'cast-point drop-ab
                                         (list tr-id) 0 dtx dty #f)))]
             ;; Arrived within <=7.5t of enemy TownHall after >=18f dwell (never interrupting backswing dwell, Storm-Bus stage, cliff transit, or raid evac!)
             [(and tr-onscreen?
                   (> (rem-batches-fn) 0)
                   (fl> tr-cargo 0.0)
                   (memq dkind '(move-to-drop hold-and-reposition))
                   (not (memq dreason '(warp-prism-backswing-dwell-hold
                                        storm-bus-stage-behind-concave
                                        cliff-ladder-transit-plateau
                                        raid-evac-escape-home
                                        raid-rotate-next-base-regen)))
                   (let ([first-f (hash-ref! mode-ht-a0
                                             (cons tr-id 'cargo-first-seen)
                                             (lambda () frame))])
                     (>= (- frame first-f) 18)) ; physics: >=18f (0.8s) intentional carry-dwell satisfied
                   (for/or ([eb (in-list enemy-bldgs)] #:when (hash? eb))
                     (and (memq (uh-sym eb) '(nexus command-center orbital-command planetary-fortress hatchery lair hive))
                          (let-values ([(bx0 by0) (uh-xy eb trx try)])
                            (fl<= (dist2d trx try bx0 by0) 7.5))))) ; physics: <=7.5t enemy mineral-line arrival
              (define raw-dtx (if dir (to-fl (transport-directive-tx dir) trx) trx))
              (define raw-dty (if dir (to-fl (transport-directive-ty dir) try) try))
              (define dtx (flmax (fl- cam-x hw-tr) (flmin (fl+ cam-x hw-tr) raw-dtx)))
              (define dty (flmax (fl- cam-y hh-tr) (flmin (fl+ cam-y hh-tr) raw-dty)))
              (when (point-in-budget-viewport? budget dtx dty)
                (emit-batch!
                 (tactical-command-batch tr-sid 'single-caster #t
                                         'cast-point drop-ab
                                         (list tr-id) 0 dtx dty #f)))]
             ;; On-screen unloaded forward harass OR main-army 5.0..9.0t rear escort Warp Prism (>10t clear of AA) morphs to Phasing (1528)
             ;; when not actively scooping/unloading cargo (off-screen phasing is governed by `pass-0d-offscreen-prism-phase!`)
             [(and tr-onscreen?
                   (> (rem-batches-fn) 0)
                   (eq? tr-sym 'warp-prism)
                   (fl<= tr-cargo 0.0)
                   (not (and dir (memq dkind '(load-unit approach-save-pickup transport-drop-point transport-drop-moving unload-at drop-moving))))
                   (>= (- frame (hash-ref mode-ht-a0 tr-id -9999))
                       UNIT-MODE-MORPH-DWELL-MIN-FRAMES)
                   (or (and (memq tr-sid '(harass-prong-a harass-prong-b))
                            (if (pair? raw-harass-anchors-a0)
                                (for/or ([ap (in-list raw-harass-anchors-a0)])
                                  (and (fl> (dist2d (car ap) (cdr ap) map-home-x map-home-y) 36.0) ; physics: >36.0t forward drop/warp anchor
                                       (fl<= (dist2d trx try (car ap) (cdr ap)) 2.5))) ; physics: <=2.5t parked at drop/warp anchor
                                (fl> (dist2d trx try map-home-x map-home-y) 36.0)) ; physics: >36.0t forward drop/warp-in anchor
                            (not (fp-enemy-aa-within? fp trx try 10.0))) ; physics: 10.0t zero-AA phasing clearance
                       (and (eq? tr-sid 'main-army)
                            (main-army-escort-prism-should-phase?
                             fp trx try has-main-a0? mstate-a0 mcx-a0 mcy-a0
                             map-home-x map-home-y map-enemy-x map-enemy-y push-target-xy))))
              (hash-set! mode-ht-a0 tr-id frame)
              (emit-batch!
               (tactical-command-batch tr-sid 'single-caster #t
                                       'batch-ability-no-target 'morph-warp-prism-phasing
                                       (list tr-id) 0 #f #f #f))]
             [dir
              (when (fl> tr-cargo 0.0)
                (hash-ref! mode-ht-a0
                           (cons tr-id 'cargo-first-seen)
                           (lambda () frame)))
              (cond
                [(eq? dkind 'load-unit)
                 (define vtag (transport-directive-target-tag dir))
                 (define vu (and (> vtag 0) (fp-ally-unit-by-tag fp vtag)))
                 (define wcd-load (if vu (uh-weapon-cd-frames vu) 0.0))
                 (when (and tr-onscreen?
                            (> (rem-batches-fn) 0)
                            vu
                            (or (not (hash-has-key? acted-tags vtag))
                                (and (not (hash-has-key? step-commanded-tags vtag))
                                     (fl>= wcd-load 10.0) ; physics: >=10.0f post-shot weapon cooldown allows Prism backswing pickup
                                     (not (unit-channel-only-locked? st oledger vu frame)))))
                   (define-values (vx vy) (uh-xy vu trx try))
                   (define hp (to-fl (hash-ref vu 'hp 50.0) 50.0))
                   (define mhp (flmax 1.0 (to-fl (hash-ref vu 'max-hp hp) hp)))
                   (define sh (to-fl (hash-ref vu 'shield 0.0) 0.0))
                   (define msh (flmax 0.0 (to-fl (hash-ref vu 'max-shield sh) sh)))
                   (define ehp-frac (fl/ (fl+ hp sh) (flmax 1.0 (fl+ mhp msh))))
                   (define wcd wcd-load)
                   (when (and (unit-click-in-view? budget vx vy 11.5 7.5)
                              (or (not (not (memq dreason INTENTIONAL-TRANSPORT-PICKUP-REASONS)))
                                  (fl<= ehp-frac EMERGENCY-SAVE-EHP-FRAC)
                                  (fl>= wcd READY-WEAPON-PICKUP-MIN-CD)))
                     (when (emit-batch!
                            (tactical-command-batch tr-sid 'single-caster #t
                                                    'cast-unit 'load
                                                    (list tr-id) vtag #f #f #f))
                       (hash-set! acted-tags vtag #t)
                       (hash-set! step-commanded-tags vtag #t))))]
                [(memq dkind '(transport-drop-moving drop-moving))
                 (cond
                   [(and tr-onscreen? (> (rem-batches-fn) 0))
                    (emit-batch!
                     (tactical-command-batch tr-sid 'single-caster #t
                                             'cast-unit drop-ab
                                             (list tr-id) tr-id #f #f #f))]
                   [tr-cg-ok?
                    (post-debounced-cam-req! (cons tr-id 'tr-drop-cam) tr-sid trx try 0.95 #f 16 64)])] ; governor-param: 64f drop glance debounce
                [(memq dkind '(transport-drop-point unload-at))
                 (define raw-dtx (to-fl (transport-directive-tx dir) trx))
                 (define raw-dty (to-fl (transport-directive-ty dir) try))
                 (cond
                   [(and (fairplay-tactical-budget-camera-fixated? budget)
                         (> (rem-batches-fn) 0)
                         (or tr-onscreen? tr-cg-ok?)
                         (point-in-budget-viewport? budget raw-dtx raw-dty))
                    (emit-batch!
                     (tactical-command-batch tr-sid (if tr-onscreen? 'single-caster 'control-group) #t
                                             'cast-point drop-ab
                                             (list tr-id) 0 raw-dtx raw-dty #f))]
                   [(and tr-onscreen? (> (rem-batches-fn) 0)
                         (fl<= (dist2d trx try raw-dtx raw-dty) 6.0))
                    (define dtx (flmax (fl- cam-x hw-tr) (flmin (fl+ cam-x hw-tr) raw-dtx)))
                    (define dty (flmax (fl- cam-y hh-tr) (flmin (fl+ cam-y hh-tr) raw-dty)))
                    (when (point-in-budget-viewport? budget dtx dty)
                      (emit-batch!
                       (tactical-command-batch tr-sid 'single-caster #t
                                               'cast-point drop-ab
                                               (list tr-id) 0 dtx dty #f)))]
                   [tr-cg-ok?
                    (post-debounced-cam-req! (cons tr-id 'tr-drop-cam) tr-sid raw-dtx raw-dty 0.95 #f 16 64)])]
                [(memq dkind '(medivac-boost ignite-afterburners))
                 (cond
                   [(and tr-onscreen? (> (rem-batches-fn) 0))
                    (emit-batch!
                     (tactical-command-batch tr-sid 'single-caster #t
                                             'batch-ability-no-target 'medivac-boost
                                             (list tr-id) 0 #f #f #f))]
                   [(and tr-cg-ok? (> (rem-off-batches-fn) 0))
                    (emit-batch!
                     (tactical-command-batch tr-sid 'control-group #f
                                             'batch-ability-no-target 'medivac-boost
                                             (list tr-id) 0 #f #f #f))])]
                [(memq dkind '(morph-warp-prism-phasing warp-prism-phasing phase))
                 (when (and tr-onscreen?
                            (> (rem-batches-fn) 0)
                            (cond
                              [(eq? tr-sid 'main-army)
                               (main-army-escort-prism-should-phase?
                                fp trx try has-main-a0? mstate-a0 mcx-a0 mcy-a0
                                map-home-x map-home-y map-enemy-x map-enemy-y push-target-xy)]
                              [(memq tr-sid '(harass-prong-a harass-prong-b))
                               (and (if (pair? raw-harass-anchors-a0)
                                        (for/or ([ap (in-list raw-harass-anchors-a0)])
                                          (and (fl> (dist2d (car ap) (cdr ap) map-home-x map-home-y) 36.0) ; physics: >36.0t forward drop/warp anchor
                                               (fl<= (dist2d trx try (car ap) (cdr ap)) 2.5))) ; physics: <=2.5t parked at drop/warp anchor
                                        (fl> (dist2d trx try map-home-x map-home-y) 36.0))
                                    (not (fp-enemy-aa-within? fp trx try 10.0)))]
                              [else (not (fp-enemy-aa-within? fp trx try 10.0))]))
                   (hash-set! mode-ht-a0 tr-id frame)
                   (emit-batch!
                    (tactical-command-batch tr-sid 'single-caster #t
                                            'batch-ability-no-target 'morph-warp-prism-phasing
                                            (list tr-id) 0 #f #f #f)))]
                [(memq dkind '(morph-warp-prism-transport warp-prism-transport unphase))
                 (define urgent-unphase?
                   (or (memq dreason '(warp-prism-unphase-emergency-save
                                       cliff-ladder-unphase-for-pickup
                                       raid-evac-unphase
                                       storm-bus-unphase-pickup))
                       (fl<= tr-ehp-frac 0.55) ; physics: <=55% EHP fragile phasing Warp Prism unphase
                       (fp-enemy-aa-within? fp trx try 9.5) ; physics: <=9.5t enemy AA closes on phased Prism
                       (and (eq? tr-sid 'main-army)
                            (main-army-escort-prism-should-unphase? fp trx try has-main-a0? mcx-a0 mcy-a0))))
                 (when urgent-unphase?
                   (cond
                     [(and tr-onscreen? (> (rem-batches-fn) 0))
                      (hash-set! mode-ht-a0 tr-id frame)
                      (emit-batch!
                       (tactical-command-batch tr-sid 'single-caster #t
                                               'batch-ability-no-target 'morph-warp-prism-transport
                                               (list tr-id) 0 #f #f #f))]
                     [(and tr-cg-ok? (> (rem-off-batches-fn) 0))
                      (hash-set! mode-ht-a0 tr-id frame)
                      (emit-batch!
                       (tactical-command-batch tr-sid 'control-group #f
                                               'batch-ability-no-target 'morph-warp-prism-transport
                                               (list tr-id) 0 #f #f #f))]))]
                [(memq dkind '(approach-save-pickup move-to-drop hold-and-reposition))
                 (define raw-dtx (to-fl (transport-directive-tx dir) trx))
                 (define raw-dty (to-fl (transport-directive-ty dir) try))
                 (cond
                   [(and tr-onscreen? (> (rem-batches-fn) 0)
                         (point-in-budget-viewport? budget raw-dtx raw-dty))
                    (unless (and (in-progress-order-ledger? oledger)
                                 (order-ledger-redundant-p2-reissue? oledger tr-id 'move 0 raw-dtx raw-dty frame))
                      (emit-batch!
                       (tactical-command-batch tr-sid 'single-caster #t
                                               'batch-move 'move
                                               (list tr-id) 0 raw-dtx raw-dty #f)))]
                   [(and tr-cg-ok? (> (rem-off-batches-fn) 0))
                    (define qtx (quantize-minimap raw-dtx))
                    (define qty (quantize-minimap raw-dty))
                    (define off-cd (if (eq? dreason 'raid-evac-escape-home) 16 20)) ; pro-data: 16f evac vs 20f routine offscreen cadence
                    (define prev-mf (hash-ref mode-ht-a0 (cons tr-id 'offscreen-tr-move) -9999))
                    (when (and (>= (- frame prev-mf) off-cd)
                               (fl>= (dist2d trx try qtx qty) 2.5)
                               (not (and (in-progress-order-ledger? oledger)
                                         (order-ledger-redundant-p2-reissue? oledger tr-id 'move 0 qtx qty frame))))
                      (when (emit-batch!
                             (tactical-command-batch tr-sid 'control-group #f
                                                     'batch-move 'move
                                                     (list tr-id) 0 qtx qty #f))
                        (hash-set! mode-ht-a0 (cons tr-id 'offscreen-tr-move) frame)))]
                   [(and tr-onscreen? (> (rem-batches-fn) 0))
                    (define dtx (flmax (fl- cam-x hw-tr) (flmin (fl+ cam-x hw-tr) raw-dtx)))
                    (define dty (flmax (fl- cam-y hh-tr) (flmin (fl+ cam-y hh-tr) raw-dty)))
                    (when (and (point-in-budget-viewport? budget dtx dty)
                               (not (and (in-progress-order-ledger? oledger)
                                         (order-ledger-redundant-p2-reissue? oledger tr-id 'move 0 dtx dty frame))))
                      (emit-batch!
                       (tactical-command-batch tr-sid 'single-caster #t
                                               'batch-move 'move
                                               (list tr-id) 0 dtx dty #f)))])]
                [else (void)])]
             [else (void)])
           ;; A retained flight order still owns this ship when the ledger
           ;; suppresses a duplicate. A support pass centered on the parent
           ;; army would otherwise send it back to the rear drop point.
           (when (and (positive? tr-cargo)
                      (eq? dkind 'move-to-drop)
                      (memq dreason '(raid-transit offensive-drop-transit-mineral-line
                                                  offensive-drop-avoid-static-aa-7.5t)))
             (hash-set! acted-tags tr-id #t))]))
      ;; Handle Zerg Overlord -> Dropperlord morph directives (`2708`, in `GLOBAL-HOTKEY-NONE-IDS`) from `plan-transport-fleet-micro`
      (for ([fd (in-list fleet-dirs)] #:when (or (> (rem-batches-fn) 0) (> (rem-off-batches-fn) 0)))
        (when (eq? (transport-directive-action fd) 'morph-overlord-transport)
          (define ov-id (transport-directive-transport-tag fd))
          (when (and (> ov-id 0) (not (hash-has-key? acted-tags ov-id)))
            (define ov-sid (owner-sid-for ov-id))
            (define ov-u (fp-ally-unit-by-tag fp ov-id))
            (define ov-onscreen?
              (and ov-u
                   (fairplay-tactical-budget-camera-fixated? budget)
                   (let-values ([(ox oy) (uh-xy ov-u cam-x cam-y)])
                     (point-in-budget-viewport? budget ox oy))))
            (cond
              [(and ov-onscreen? (> (rem-batches-fn) 0))
               (emit-batch!
                (tactical-command-batch ov-sid 'single-caster #t
                                        'batch-ability-no-target 'morph-overlord-transport
                                        (list ov-id) 0 #f #f #f))]
              [(and (cg-bound-sid? ov-sid) (> (rem-off-batches-fn) 0))
               (emit-batch!
                (tactical-command-batch ov-sid 'control-group #f
                                        'batch-ability-no-target 'morph-overlord-transport
                                        (list ov-id) 0 #f #f #f))])))))
    ;; A0.3 Counter-Nydus Focus-Fire (`plan-counter-nydus-worm-tactics`) on emerging enemy `nydus-canal` / `nydus-worm`
    (when (and (> (rem-batches-fn) 0)
               (or (> (fp-enemy-count fp 'nydus-canal) 0)
                   (> (fp-enemy-count fp 'nydus-worm) 0)))
      (define enemy-worms-a0
        (for/list ([eb (in-list enemy-bldgs)]
                   #:when (and (hash? eb) (memq (uh-sym eb) '(nydus-canal nydus-worm))))
          eb))
      (when (pair? enemy-worms-a0)
        (define cny-obs
          (hasheq 'frame frame
                  'base-x map-home-x 'base-y map-home-y
                  'nat-x map-nat-x 'nat-y map-nat-y
                  'enemy-race 'Zerg
                  'ally-units (filter (lambda (u) (not (hash-has-key? acted-tags (uh-tag u)))) onscreen-units)
                  'enemy-units enemy-units
                  'enemy-buildings enemy-bldgs))
        (define cny-acts (plan-counter-nydus-worm-tactics cny-obs))
        (define sorted-eworms
          (sort enemy-worms-a0 < #:key (lambda (ew) (uh-progress ew))))
        (for ([ew (in-list sorted-eworms)] #:when (> (rem-batches-fn) 0))
          (define ewid (uh-tag ew))
          (define-values (ewx ewy) (uh-xy ew map-home-x map-home-y))
          (define ew-in-vp?
            (and (fairplay-tactical-budget-camera-fixated? budget)
                 (unit-click-in-view? budget ewx ewy)))
          (cond
            [ew-in-vp?
             (define planned-tags
               (remove-duplicates
                (for/fold ([acc '()]) ([act (in-list cny-acts)])
                  (if (and (pair? act)
                           (memq (car act) '(focus-fire pull-workers-attack))
                           (>= (length act) 3)
                           (list? (second act))
                           (equal? (third act) ewid))
                      (append (filter (lambda (tid)
                                        (and (exact-positive-integer? tid)
                                             (not (hash-has-key? acted-tags tid))))
                                      (second act))
                              acc)
                      acc))
                =))
             (define eff-attackers
               (if (>= (length planned-tags) 4)
                   planned-tags
                   (for/fold ([ts planned-tags]) ([u (in-list onscreen-units)])
                     (define ut (uh-tag u))
                     (define usym (uh-sym u))
                     (if (and (not (memv ut ts))
                              (not (hash-has-key? acted-tags ut))
                              (not (uh-flying? u))
                              (not (memq usym '(high-templar sentry infestor viper disruptor disruptor-phased larva egg))))
                         (let-values ([(ux uy) (uh-xy u ewx ewy)])
                           (if (fl<= (dist2d ux uy ewx ewy) 16.0)
                               (append ts (list ut))
                               ts))
                         ts))))
             (when (and (pair? eff-attackers)
                        (or (< live-combat 8) (>= (length eff-attackers) 4) (< (uh-progress ew) 1.0))) ; physics: emerging Nydus emergency focus-fire
               (emit-batch!
                (tactical-command-batch sid (if (= (length eff-attackers) 1) 'single-caster 'viewport-box) #t
                                        'batch-attack-unit 'attack
                                        eff-attackers ewid #f #f #f)))]
            [(or (fl<= (dist2d ewx ewy map-home-x map-home-y) 28.0)
                 (fl<= (dist2d ewx ewy map-nat-x map-nat-y) 28.0))
             (post-debounced-cam-req! (cons ewid 'counter-nydus-cam) 'home-defense ewx ewy 1.04 #t 16 48)]))))
    ;; A0.4 Zerg Offensive & Evac Nydus Worm Tactics (`plan-nydus-worm-tactics`)
    (when (and (eq? (frame-perception-race fp) 'Zerg)
               (or (> (fp-ally-count fp 'nydus-network) 0)
                   (> (fp-ally-count fp 'nydus-canal) 0)
                   (> (fp-ally-count fp 'nydus-worm) 0)))
      (define ally-nydus-bldgs
        (for/fold ([acc '()]) ([i (in-range (spatial-grid-count ally-all-g))])
          (define ae (vector-ref ally-all-v i))
          (if (and (fp-entry-bldg? ae)
                   (memq (fp-entry-sym ae) '(nydus-network nydus-canal nydus-worm)))
              (cons (fp-entry-unit ae) acc)
              acc)))
      (when (pair? ally-nydus-bldgs)
        (define nydus-seen-u (make-hasheqv))
        (define nydus-ally-units '())
        (define (push-nydus-u! re)
          (define u (if (fp-entry? re) (fp-entry-unit re) re))
          (when (hash? u)
            (define tid (uh-tag u))
            (when (and (> tid 0) (not (hash-has-key? nydus-seen-u tid)))
              (hash-set! nydus-seen-u tid #t)
              (set! nydus-ally-units (cons u nydus-ally-units)))))
        (for ([u (in-list onscreen-units)]) (push-nydus-u! u))
        (for ([ce (in-list (frame-perception-ally-combat-units fp))]) (push-nydus-u! ce))
        (for ([qe (in-list (frame-perception-ally-queens fp))]) (push-nydus-u! qe))
        (for ([de (in-list (frame-perception-ally-detectors fp))]) (push-nydus-u! de))
        (for ([te (in-list (frame-perception-ally-transports fp))]) (push-nydus-u! te))
        (define nydus-obs
          (hasheq 'frame frame
                  'base-x map-home-x 'base-y map-home-y
                  'nat-x map-nat-x 'nat-y map-nat-y
                  'enemy-x map-enemy-x 'enemy-y map-enemy-y
                  'ally-buildings ally-nydus-bldgs
                  'ally-units nydus-ally-units
                  'enemy-units enemy-units
                  'enemy-buildings enemy-bldgs))
        (define ny-acts (plan-nydus-worm-tactics nydus-obs))
        (define (nydus-bldg-by-id bid)
          (for/or ([nb (in-list ally-nydus-bldgs)])
            (and (hash? nb) (= (uh-tag nb) bid) nb)))
        (for ([na (in-list ny-acts)] #:when (or (> (rem-batches-fn) 0) (> (rem-off-batches-fn) 0)))
          (when (pair? na)
            (case (car na)
              [(build-nydus-worm)
               (when (= (length na) 4)
                 (define net-id (second na))
                 (define fwx (to-fl (third na) map-enemy-x))
                 (define fwy (to-fl (fourth na) map-enemy-y))
                 (define prev-wf (hash-ref mode-ht-a0 (cons net-id 'build-nydus-worm) -9999))
                 (when (and (exact-positive-integer? net-id)
                            (not (hash-has-key? acted-tags net-id))
                            (>= (- frame prev-wf) 48)) ; pro-data: 48f Nydus summon retry cadence
                   (if (and (> (rem-batches-fn) 0)
                            (fairplay-tactical-budget-camera-fixated? budget)
                            (point-in-budget-viewport? budget fwx fwy))
                       (when (emit-batch!
                              (tactical-command-batch 'cg-macro-prod 'control-group #t
                                                      'cast-point 'nydus-worm
                                                      (list net-id) 0 fwx fwy #f))
                         (hash-set! mode-ht-a0 (cons net-id 'build-nydus-worm) frame))
                       (post-debounced-cam-req! (cons net-id 'nydus-summon-cam) 'main-army fwx fwy 0.94 #f 16 72))))]
              [(nydus-unload)
               (when (>= (length na) 2)
                 (define wid (second na))
                 (define wu (and (exact-positive-integer? wid) (nydus-bldg-by-id wid)))
                 (when (and wu (not (hash-has-key? acted-tags wid)))
                   (define-values (wx wy) (uh-xy wu map-enemy-x map-enemy-y))
                   (define unload-sym (if (eq? (uh-sym wu) 'nydus-network) 'nydus-unload 'nydus-worm-unload))
                   (if (and (> (rem-batches-fn) 0)
                            (fairplay-tactical-budget-camera-fixated? budget)
                            (unit-click-in-view? budget wx wy))
                       (emit-batch!
                        (tactical-command-batch 'cg-macro-prod 'single-caster #t
                                                'batch-ability-no-target unload-sym
                                                (list wid) 0 #f #f #f))
                       (post-debounced-cam-req! (cons wid 'nydus-unload-cam) 'main-army wx wy 0.97 #t 16 64))))]
              [(nydus-load)
               (when (= (length na) 3)
                 (define cid (second na))
                 (define uid (third na))
                 (define cu (and (exact-positive-integer? cid) (nydus-bldg-by-id cid)))
                 (define au (and (exact-positive-integer? uid) (fp-ally-unit-by-tag fp uid)))
                 (when (and cu au
                            (not (hash-has-key? acted-tags cid))
                            (not (hash-has-key? acted-tags uid)))
                   (define-values (cx0 cy0) (uh-xy cu map-home-x map-home-y))
                   (define-values (ux0 uy0) (uh-xy au cx0 cy0))
                   (define load-sym (if (eq? (uh-sym cu) 'nydus-network) 'nydus-load 'nydus-worm-load))
                   (cond
                     [(and (> (rem-batches-fn) 0)
                           (fairplay-tactical-budget-camera-fixated? budget)
                           (unit-click-in-view? budget cx0 cy0)
                           (point-in-budget-viewport? budget ux0 uy0))
                      (when (emit-batch!
                             (tactical-command-batch 'cg-macro-prod 'single-caster #t
                                                     'cast-unit load-sym
                                                     (list cid) uid #f #f #f))
                        (hash-set! acted-tags uid #t)
                        (hash-set! step-commanded-tags uid #t))]
                     [(eq? (uh-sym cu) 'nydus-network)
                      (post-debounced-cam-req! (cons cid 'nydus-load-cam) 'base-macro cx0 cy0 0.92 #f 16 72)])))]
              [(move)
               (when (= (length na) 4)
                 (define sp-id (second na))
                 (define sp-u (and (exact-positive-integer? sp-id) (fp-ally-unit-by-tag fp sp-id)))
                 (when (and sp-u
                            (not (hash-has-key? acted-tags sp-id))
                            (memq (uh-sym sp-u) '(overseer overseer-siege-mode overlord changeling
                                                  changeling-zealot changeling-marine changeling-marine-shield
                                                  changeling-zergling changeling-zergling-wings)))
                   (define sp-sid (owner-sid-for sp-id))
                   (define ftx (to-fl (third na) map-enemy-x))
                   (define fty (to-fl (fourth na) map-enemy-y))
                   (cond
                     [(and (> (rem-batches-fn) 0)
                           (fairplay-tactical-budget-camera-fixated? budget)
                           (point-in-budget-viewport? budget ftx fty))
                      (emit-batch!
                       (tactical-command-batch sp-sid 'single-caster #t
                                               'batch-move 'move
                                               (list sp-id) 0 ftx fty #f))]
                     [(and (cg-bound-sid? sp-sid) (> (rem-off-batches-fn) 0))
                      (define qtx (quantize-minimap ftx))
                      (define qty (quantize-minimap fty))
                      (define prev-sf (hash-ref mode-ht-a0 (cons sp-id 'nydus-spotter-move) -9999))
                      (when (>= (- frame prev-sf) 20) ; pro-data: 20f offscreen spotter minimap cadence
                        (when (emit-batch!
                               (tactical-command-batch sp-sid 'control-group #f
                                                       'batch-move 'move
                                                       (list sp-id) 0 qtx qty #f))
                          (hash-set! mode-ht-a0 (cons sp-id 'nydus-spotter-move) frame)))])))]
              [else (void)])))))))

(define (step-squad-abilities! st fp squad-view budget oledger
                               #:main-worker-raid? [main-worker-raid? #f]
                               #:support-tags [support-tags '()]
                               #:owner-lookup [owner-lookup #f]
                               #:main-squad-view [main-squad-view #f]
                               #:ally-upgrades [ally-upgrades '()]
                               #:effects [effects '()]
                               #:nuke-points [nuke-points '()]
                               #:allow-forward-blink? [allow-forward-blink? #t]
                               #:push-target-xy [push-target-xy #f]
                               #:breach-target-xy [breach-target-xy #f]
                               #:harass-anchor-xy [harass-anchor-xy #f]
                               #:drop-objective [drop-objective #f]
                               #:known-enemy-pts [known-enemy-pts '()]
                               #:cliff-siege-pts [cliff-siege-pts '()]
                               #:owm-tech-entropy [owm-tech-entropy 0.0]
                               #:owm-enemy-staleness-sec [owm-enemy-staleness-sec -1.0]
                               #:max-batches [max-batches 2]
                               #:max-offscreen-batches [max-offscreen-batches #f]
                               #:evacuating-workers [evacuating-workers (seteqv)]
                               #:prior-acted-tags [prior-acted-tags #f])
  (define frame (fairplay-tactical-budget-frame budget))
  (define-values (map-home-x map-home-y map-nat-x map-nat-y map-enemy-x map-enemy-y)
    (resolve-map-home-and-enemy-xy fp))
  (define active-nuke-pts
    (extract-active-nuke-points effects nuke-points map-nat-x map-nat-y))
  (define (point-near-active-nuke? px py [rad 12.0]) ; physics: 12.0t Nuke blast + SCV safety keep-out radius
    (for/or ([np (in-list active-nuke-pts)])
      (fl<= (dist2d px py (car np) (cdr np)) rad)))
  (define sid (squad-view-id squad-view))
  (define sstate (squad-view-state squad-view))
  (define scx (squad-view-centroid-x squad-view))
  (define scy (squad-view-centroid-y squad-view))
  ;; Anchor fallback points and endgame sweeps to the squad, never to the
  ;; unrelated observer position or the origin of an unbounded viewport.
  (define global? (global-tactical-budget? budget))
  (define cam-x (if global? scx (fairplay-tactical-budget-cam-x budget)))
  (define cam-y (if global? scy (fairplay-tactical-budget-cam-y budget)))
  (define claims (squad-ability-state-claims st))
  (prune-spell-claims! claims frame)
  (ensure-transport-tracker-synced! st fp frame)

  (define support-set (make-hasheqv))
  (for ([st-id (in-list support-tags)])
    (hash-set! support-set st-id #t))
  (define (owner-sid-for uid)
    (or (and owner-lookup (owner-lookup uid))
        (if (hash-has-key? support-set uid) 'detectors-support sid)))
  (define (resolved-batch-owner uid fallback-sid)
    (if (memq fallback-sid '(nova-ball adept-shades))
        (let ([u0 (and (frame-perception? fp) (fp-ally-unit-by-tag fp uid))])
          (if (and u0 (memq (uh-sym u0) '(disruptor-phased adept-phase-shift)))
              fallback-sid
              (or (and owner-lookup (owner-lookup uid)) fallback-sid)))
        (or (and owner-lookup (owner-lookup uid))
            fallback-sid)))
  (define live-combat
    (if (frame-perception? fp)
        (length (frame-perception-ally-combat-units fp))
        (length (squad-view-unit-tags squad-view))))
  (let ([init-nova-req (active-ally-nova-camera-request fp st)])
    (hash-set! (squad-ability-state-mode-last-frame-ht st)
               'step-camera-requests
               (if init-nova-req (list init-nova-req) '())))

  (define acted-tags (make-hasheqv))
  (define step-commanded-tags (make-hasheqv))
  ;; Mineral defense owns these workers between move orders too. Reserve
  ;; them before selecting either the group crew or individual casters.
  (for ([tag (in-set evacuating-workers)])
    (hash-set! acted-tags tag #t))
  (when (in-progress-order-ledger? oledger)
    (for ([(t v) (in-hash (in-progress-order-ledger-step-issued-units oledger))] #:when v)
      (hash-set! step-commanded-tags t #t)))
  (cond
    [(hash? prior-acted-tags)
     (for ([(t v) (in-hash prior-acted-tags)] #:when v)
       (hash-set! acted-tags t #t)
       (hash-set! step-commanded-tags t #t))]
    [(list? prior-acted-tags)
     (for ([t (in-list prior-acted-tags)] #:when (exact-integer? t))
       (hash-set! acted-tags t #t)
       (hash-set! step-commanded-tags t #t))])
  (define batches-rev '())
  (define rem-batches max-batches)
  (define rem-off-batches
    (if (exact-nonnegative-integer? max-offscreen-batches)
        max-offscreen-batches
        (fairplay-tactical-budget-max-offscreen-batches budget)))

  (define (emit-batch! b)
    (define need-vp? (tactical-command-batch-requires-viewport? b))
    (cond
      [(if need-vp? (<= rem-batches 0) (<= rem-off-batches 0)) #f]
      [else
       (define emitted-any? #f)
       (define fallback-sid (tactical-command-batch-squad-id b))
       (define fresh-tags
         (remove-duplicates
          (filter (lambda (t) (not (hash-has-key? acted-tags t)))
                  (tactical-command-batch-unit-tags b))
          =))
       (cond
         [(null? fresh-tags) (void)]
         [(eq? (tactical-command-batch-ability-sym b) 'archon-warp)
          (when (= (length fresh-tags) 2) ; physics: SC2 Archon merge requires exact 2 Templar tags
            (define o1 (resolved-batch-owner (first fresh-tags) fallback-sid))
            (define o2 (resolved-batch-owner (second fresh-tags) fallback-sid))
            (when (eq? o1 o2)
              (for ([t (in-list fresh-tags)])
                (hash-set! acted-tags t #t)
                (hash-set! step-commanded-tags t #t))
              (set! batches-rev
                    (cons (struct-copy tactical-command-batch b
                                       [squad-id o1]
                                       [unit-tags fresh-tags])
                          batches-rev))
              (if need-vp?
                  (set! rem-batches (- rem-batches 1))
                  (set! rem-off-batches (- rem-off-batches 1)))
              (set! emitted-any? #t)))]
         [else
          (define owner-order-rev '())
          (define by-owner (make-hasheq))
          (for ([t (in-list fresh-tags)])
            (define grp-sid (resolved-batch-owner t fallback-sid))
            (unless (hash-has-key? by-owner grp-sid)
              (set! owner-order-rev (cons grp-sid owner-order-rev)))
            (hash-set! by-owner grp-sid (cons t (hash-ref by-owner grp-sid '()))))
          (for ([grp-sid (in-list (reverse owner-order-rev))]
                #:when (if need-vp? (> rem-batches 0) (> rem-off-batches 0)))
            (define grp-tags (reverse (hash-ref by-owner grp-sid '())))
            (when (pair? grp-tags)
              (for ([t (in-list grp-tags)])
                (hash-set! acted-tags t #t)
                (hash-set! step-commanded-tags t #t))
              (set! batches-rev
                    (cons (struct-copy tactical-command-batch b
                                       [squad-id grp-sid]
                                       [unit-tags grp-tags])
                          batches-rev))
              (if need-vp?
                  (set! rem-batches (- rem-batches 1))
                  (set! rem-off-batches (- rem-off-batches 1)))
              (set! emitted-any? #t)))])
       emitted-any?]))

  ;; Reserve at most 1 dedicated Inject Queen (25 <= energy < 75 within 10.0t) per Zerg TownHall,
  ;; and include viewport-visible >= 50e base Queens in `onscreen-units` for Transfuse!
  (define zerg-th-pts
    (for/fold ([acc '()])
              ([th (in-list (append (frame-perception-ally-completed-ths fp)
                                    (frame-perception-ally-ths fp)))])
      (define bh (if (fp-entry? th) (fp-entry-unit th) th))
      (if (and (hash? bh) (memq (uh-sym bh) '(hatchery lair hive)))
          (let-values ([(bx by) (uh-xy bh cam-x cam-y)])
            (cons (cons bx by) acc))
          acc)))
  (define all-fp-queens
    (for/fold ([acc '()]) ([qe (in-list (frame-perception-ally-queens fp))])
      (define qu (if (fp-entry? qe) (fp-entry-unit qe) qe))
      (if (and (hash? qu) (> (uh-tag qu) 0)) (cons qu acc) acc)))
  (define inject-queen-tags
    (let ([reserved (make-hasheqv)])
      (for ([thp (in-list zerg-th-pts)])
        (define bx (car thp))
        (define by (cdr thp))
        (define best-q
          (for/fold ([bq #f] [bd 10.01] #:result bq) ; physics: 10.0t Hatchery Inject Queen tether
                    ([qu (in-list all-fp-queens)])
            (define qid (uh-tag qu))
            (define qen (to-fl (hash-ref qu 'energy 0.0) 0.0))
            (if (and (not (hash-has-key? reserved qid))
                     (fl>= qen 25.0) ; physics: 25.0e Inject Larva cost
                     (fl< qen 75.0)) ; pro-data: >= 75.0e Queen has surplus energy for Transfuse
                (let-values ([(qx qy) (uh-xy qu bx by)])
                  (define d (dist2d qx qy bx by))
                  (if (fl< d bd) (values qid d) (values bq bd)))
                (values bq bd))))
        (when best-q
          (hash-set! reserved best-q #t)))
      (hash-keys reserved)))

  ;; Collect viewport-visible squad + support unit hashes & mark channel/swing-locked units
  (define combined-tags
    (remove-duplicates (append (squad-view-unit-tags squad-view) support-tags) =))
  (define seen-onscreen (make-hasheqv))
  (define swing-locked-ravagers (make-hasheqv))
  (define base-onscreen-units
    (for/fold ([acc '()]) ([t (in-list combined-tags)])
      (define u (fp-ally-unit-by-tag fp t))
      ;; Channel protection excludes active casters from the trial planner.
      ;; Save the observation before filtering, even when no action is issued.
      (when (and u (eq? (uh-sym u) 'battlecruiser))
        (observe-bc-yamato! (squad-ability-state-claims st) u frame))
      (cond
        [(or (not u)
             (eq? (hash-ref u 'hallucination? (hash-ref u 'is-hallucination #f)) #t))
         acc]
        [(unit-channel-or-swing-locked? st oledger u frame fp ally-upgrades)
         (cond
           [(ravager-bile-ready-unchanneled? st oledger u frame)
            (define-values (ux uy) (uh-xy u cam-x cam-y))
            (if (point-in-budget-viewport? budget ux uy)
                (begin (hash-set! swing-locked-ravagers t #t)
                       (hash-set! seen-onscreen t #t)
                       (cons u acc))
                (begin (hash-set! acted-tags t #t) acc))]
           [else
            (unless (mobile-backswing-only? st oledger u frame fp sstate)
              (hash-set! acted-tags t #t))
            acc])]
        [else
         (define-values (ux uy) (uh-xy u cam-x cam-y))
         (if (point-in-budget-viewport? budget ux uy)
             (begin (hash-set! seen-onscreen t #t) (cons u acc))
             acc)])))
  ;; Augment onscreen-units with non-inject >= 50e base Queens (or emergency Transfuse Queens) on camera
  (define queen-onscreen-units
    (for/fold ([acc base-onscreen-units]) ([qu (in-list all-fp-queens)])
      (define qid (uh-tag qu))
      (define qen (to-fl (hash-ref qu 'energy 0.0) 0.0))
      (cond
        [(or (hash-has-key? seen-onscreen qid)
             (hash-has-key? acted-tags qid)
             (fl< qen 50.0)) ; physics: 50.0e Queen Transfusion energy requirement
         acc]
        [(unit-channel-or-swing-locked? st oledger qu frame fp ally-upgrades)
         (hash-set! acted-tags qid #t)
         acc]
        [else
         (define-values (qx qy) (uh-xy qu cam-x cam-y))
         (if (and (point-in-budget-viewport? budget qx qy)
                  (or (not (memv qid inject-queen-tags))
                      ;; A small defender cannot meet the usual 50 HP injury threshold.
                      (fp-active-enemy-combat-within? fp qx qy 10.0) ; physics: Queen combat radius
                      (for/or ([ae (in-list (fp-grid-query-radius (frame-perception-ally-all-grid fp) qx qy 10.0))]) ; physics: 7.0t Transfuse + 3.0t step
                        (define au (fp-entry-unit ae))
                        (and (hash? au)
                             (not (= (uh-tag au) qid))
                             (let* ([hp (to-fl (hash-ref au 'hp 100.0) 100.0)]
                                    [mhp (flmax 1.0 (to-fl (hash-ref au 'max-hp hp) hp))])
                               (and (fl>= (fl- mhp hp) 50.0) (fl< (fl/ hp mhp) 0.72)))))))
             (begin (hash-set! seen-onscreen qid #t) (cons qu acc))
             acc)])))
  ;; Augment onscreen-units with viewport-visible held Vipers, Sentries, & Bile-ready Ravagers
  ;; so on-screen Consume, GuardianShield, and Corrosive Bile always service visible casters
  ;; regardless of primary squad slice.
  (define caster-onscreen-units
    (for/fold ([acc
                (for/fold ([racc queen-onscreen-units])
                          ([ce (in-list (frame-perception-ally-combat-units fp))])
                  (define cu (if (fp-entry? ce) (fp-entry-unit ce) ce))
                  (define cid (if (hash? cu) (uh-tag cu) 0))
                  (cond
                    [(or (<= cid 0)
                         (not (eq? (uh-sym cu) 'ravager))
                         (hash-has-key? seen-onscreen cid)
                         (hash-has-key? acted-tags cid)
                         (eq? (hash-ref cu 'hallucination? (hash-ref cu 'is-hallucination #f)) #t)
                         (eq? (resolved-batch-owner cid sid) 'recon-scout)
                         (not (ravager-bile-ready-unchanneled? st oledger cu frame)))
                     racc]
                    [else
                     (define-values (cx0 cy0) (uh-xy cu cam-x cam-y))
                     (if (point-in-budget-viewport? budget cx0 cy0)
                         (begin
                           (when (unit-channel-or-swing-locked? st oledger cu frame fp ally-upgrades)
                             (hash-set! swing-locked-ravagers cid #t))
                           (hash-set! seen-onscreen cid #t)
                           (cons cu racc))
                         racc)]))])
              ([ce (in-list (frame-perception-ally-spellcasters fp))])
      (define cu (if (fp-entry? ce) (fp-entry-unit ce) ce))
      (define cid (if (hash? cu) (uh-tag cu) 0))
      (cond
        [(or (<= cid 0)
             (not (memq (uh-sym cu) '(viper sentry)))
             (hash-has-key? seen-onscreen cid)
             (hash-has-key? acted-tags cid)
             (eq? (hash-ref cu 'hallucination? (hash-ref cu 'is-hallucination #f)) #t)
             (eq? (resolved-batch-owner cid sid) 'recon-scout))
         acc]
        [(unit-channel-or-swing-locked? st oledger cu frame fp ally-upgrades)
         (hash-set! acted-tags cid #t)
         acc]
        [else
         (define-values (cx0 cy0) (uh-xy cu cam-x cam-y))
         (if (point-in-budget-viewport? budget cx0 cy0)
             (begin (hash-set! seen-onscreen cid #t) (cons cu acc))
             acc)])))
  ;; Include up to 6 healthy (hp >= 25) on-screen mining SCVs when a friendly Bunker, PF, Tank, or Thor is damaged or threatened <=18t
  (define repair-anchor-xy
    (let ([ag0 (frame-perception-ally-all-grid fp)]
          [eg0 (frame-perception-enemy-all-grid fp)])
      (define av0 (spatial-grid-entries ag0))
      (for/or ([i (in-range (spatial-grid-count ag0))])
        (define ae (vector-ref av0 i))
        (define asym (fp-entry-sym ae))
        (define au (fp-entry-unit ae))
        (and (hash? au)
             (memq asym '(bunker planetary-fortress missile-turret siege-tank siege-tank-sieged thor thor-ap))
             (or (not (fp-entry-bldg? ae)) (fl>= (uh-progress au) 0.999))
             (not (point-near-active-nuke? (fp-entry-x ae) (fp-entry-y ae) 12.0)) ; physics: 12.0t Nuke keep-out
             (point-in-budget-viewport? budget (fp-entry-x ae) (fp-entry-y ae))
             (or (fl< (uh-hp-frac au) 0.999)
                 (for/or ([ee (in-list (fp-grid-query-radius eg0 (fp-entry-x ae) (fp-entry-y ae) 18.0))]) ; physics: 18.0t threat horizon
                   (and (not (fp-entry-bldg? ee))
                        (not (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed overlord observer))))))
             (cons (fp-entry-x ae) (fp-entry-y ae))))))
  (define repair-crews
    (if (memq (frame-perception-race fp) '(Zerg Protoss))
        #hasheqv()
        (sync-repair-crews! fp claims frame evacuating-workers)))
  (define onscreen-units
    (if (not repair-anchor-xy)
        caster-onscreen-units
        (let* ([rax (car repair-anchor-xy)] [ray (cdr repair-anchor-xy)]
               [sorted-ws
                (sort (for/fold ([wacc '()]) ([we (in-list (frame-perception-ally-workers fp))])
                        (define wu (if (fp-entry? we) (fp-entry-unit we) we))
                        (if (and (hash? wu) (eq? (uh-sym wu) 'scv)) (cons wu wacc) wacc))
                      <
                      #:key (lambda (wu) (let-values ([(wx wy) (uh-xy wu rax ray)]) (dist2d wx wy rax ray))))])
          (for/fold ([acc caster-onscreen-units] [added 0] #:result acc) ([wu (in-list sorted-ws)])
            (define wid (uh-tag wu))
            (define-values (wx wy) (uh-xy wu cam-x cam-y))
            (define constructing?
              (for/or ([o (in-list (let ([v (hash-ref wu 'orders '())]) (if (list? v) v '())))])
                (define aid (if (hash? o) (hash-ref o 'ability-id 0) 0))
                (<= 318 aid 333)))
            (if (and (< added 6) ; governor-param: up to 6 healthy on-screen mining SCVs
                     (> wid 0)
                     (not (hash-has-key? seen-onscreen wid))
                     (not (hash-has-key? repair-crews wid))
                     (not (hash-has-key? acted-tags wid))
                     (not constructing?)
                     (fl>= (to-fl (hash-ref wu 'hp 45.0) 45.0) 25.0) ; physics: >=25 HP healthy SCV floor
                     (point-in-budget-viewport? budget wx wy))
                (begin (hash-set! seen-onscreen wid #t)
                       (values (cons wu acc) (+ added 1)))
                (values acc added))))))

  ;; Global Hotkey Pass 0: Orbital Command Emergency & Endgame Sweep Scanner Sweep (399)
  (when (and (> rem-batches 0) (fairplay-tactical-budget-camera-fixated? budget))
    (define mode-last-ht0 (squad-ability-state-mode-last-frame-ht st))
    (define stealth-list (frame-perception-enemy-cloaked-or-burrowed fp))
    (define ally-ths
      (append (frame-perception-ally-completed-ths fp) (frame-perception-ally-ths fp)))
    (define ready-oc-cands
      (for/fold ([acc '()]) ([th (in-list ally-ths)])
        (define bh (if (fp-entry? th) (fp-entry-unit th) th))
        (if (and (hash? bh)
                 (eq? (uh-sym bh) 'orbital-command)
                 (fl>= (to-fl (hash-ref bh 'energy 0.0) 0.0) 50.0) ; physics: 50.0 energy Scanner Sweep cost
                 (> (- frame (hash-ref mode-last-ht0 (cons (uh-tag bh) 'scanner-sweep) -9999)) 24)) ; pro-data: 24f OC cast debounce
            (cons bh acc)
            acc)))
    ;; Prefer an Orbital Command already busy with SCV training so Scanner Sweep (399) never collides with same-tick train-scv (524)
    (define ready-oc
      (or (for/or ([bh (in-list (reverse ready-oc-cands))])
            (and (pair? (hash-ref bh 'orders '())) bh))
          (and (pair? ready-oc-cands) (last ready-oc-cands))))
    (when ready-oc
      (define ally-dets (frame-perception-ally-detectors fp))
      (define nuke-ghost-scan
        (and (pair? active-nuke-pts)
             (for/or ([np (in-list active-nuke-pts)])
               (define nx (car np))
               (define ny (cdr np))
               (define nuke-key
                 (list 'nuke-scan-cell (exact-round (fl/ nx 4.0)) (exact-round (fl/ ny 4.0)))) ; physics: 4.0t Nuke red-dot dedup cell
               (define threatens-ally?
                 (fp-grid-ormap-within
                  (frame-perception-ally-all-grid fp) nx ny 12.0 ; physics: 12.0t Nuke threat radius to structures/combat units
                  (lambda (ae _d2) (or (fp-entry-bldg? ae) (fp-entry-combat? ae)))
                  #:include-bldgs? #t))
               (define revealed-ghost-125?
                 (fp-grid-ormap-within
                  (frame-perception-enemy-all-grid fp) nx ny 12.5 ; physics: 12.0t Nuke channel range + 0.5t margin
                  (lambda (ee _d2)
                    (and (eq? (fp-entry-sym ee) 'ghost)
                         (let ([eu (fp-entry-unit ee)])
                           (and (hash? eu)
                                (not (eqv? (hash-ref eu 'cloak 0) 1))
                                (not (eqv? (hash-ref eu 'cloak-state 0) 1))
                                (not (eqv? (hash-ref eu 'display-type 1) 3))))))
                  #:include-bldgs? #f))
               (and threatens-ally?
                    (not revealed-ghost-125?)
                    (> (- frame (hash-ref mode-last-ht0 nuke-key -9999)) 160) ; pro-data: 160f per-nuke-point scan cooldown
                    (let* ([shim-xy
                            (for/or ([se (in-list stealth-list)])
                              (define sh (if (fp-entry? se) (fp-entry-unit se) se))
                              (and (hash? sh)
                                   (let-values ([(sx0 sy0) (uh-xy sh nx ny)])
                                     (and (fl>= (dist2d nx ny sx0 sy0) 1.0)
                                          (fl<= (dist2d nx ny sx0 sy0) 13.5) ; physics: <=13.5t cloaked Ghost shimmer near red dot
                                          (cons sx0 sy0)))))]
                           [ref-ex (if shim-xy (car shim-xy)
                                       (if (fl>= (dist2d nx ny map-enemy-x map-enemy-y) 4.0)
                                           map-enemy-x
                                           (fl- (fl* 2.0 nx) map-home-x)))]
                           [ref-ey (if shim-xy (cdr shim-xy)
                                       (if (fl>= (dist2d nx ny map-enemy-x map-enemy-y) 4.0)
                                           map-enemy-y
                                           (fl- (fl* 2.0 ny) map-home-y)))]
                           [dx-n (fl- ref-ex nx)]
                           [dy-n (fl- ref-ey ny)]
                           [dn (flmax 0.01 (flsqrt (fl+ (fl* dx-n dx-n) (fl* dy-n dy-n))))]
                           [ux-n (fl/ dx-n dn)]
                           [uy-n (fl/ dy-n dn)]
                           [arc-covered?
                            (for/or ([de (in-list ally-dets)])
                              (define dh (if (fp-entry? de) (fp-entry-unit de) de))
                              (let-values ([(dx0 dy0) (uh-xy dh 0.0 0.0)])
                                (fl<= (dist2d dx0 dy0 (fl+ nx (fl* 10.5 ux-n)) (fl+ ny (fl* 10.5 uy-n))) 10.0)))] ; physics: 11.0t detector covering 12.0t Ghost approach arc
                           [nsx (clamp-playable-xy (fl+ nx (fl* 5.5 ux-n)))] ; physics: 5.5t (5.0..6.0t) approach-offset Scanner Sweep
                           [nsy (clamp-playable-xy (fl+ ny (fl* 5.5 uy-n)))])
                      (and (not arc-covered?)
                           (if (point-in-budget-viewport? budget nsx nsy)
                               (list nsx nsy nuke-key)
                               (begin
                                 (hash-set! mode-last-ht0 'step-camera-requests
                                            (cons (camera-salience-request 'home-defense nsx nsy 1.06 #t 12) ; governor-param: urgent Nuke Ghost-cancel scan camera glance
                                                  (hash-ref mode-last-ht0 'step-camera-requests '())))
                                 #f))))))))
      (define target-stealth
        (or nuke-ghost-scan
            (and (pair? stealth-list)
                 (for/or ([se (in-list stealth-list)])
                   (define sh (if (fp-entry? se) (fp-entry-unit se) se))
                   (define ssym (uh-sym sh))
                   (and (hash? sh)
                        (not (eq? (hash-ref sh 'detected? #f) #t))
                        (not (eqv? (hash-ref sh 'cloak 0) 2)) ; sc2-constant: CloakedDetected
                        (not (memq ssym '(creep-tumor creep-tumor-burrowed creep-tumor-queen)))
                        (or (eqv? (hash-ref sh 'cloak 0) 1)
                            (eq? (hash-ref sh 'burrowed #f) #t)
                            (eq? (hash-ref sh 'is-burrowed #f) #t))
                        (let-values ([(sx sy) (uh-xy sh scx scy)])
                          (define near-squad-or-base?
                            (or (fl<= (dist2d sx sy scx scy) 18.0) ; physics: 18.0t combat squad stealth engagement range
                                (for/or ([th (in-list ally-ths)])
                                  (define thh (if (fp-entry? th) (fp-entry-unit th) th))
                                  (let-values ([(bx by) (uh-xy thh 32.0 32.0)])
                                    (fl<= (dist2d sx sy bx by) 20.0))))) ; physics: 20.0t own-base DT/Banshee defense range
                          (define already-detected?
                            (for/or ([de (in-list ally-dets)])
                              (define dh (if (fp-entry? de) (fp-entry-unit de) de))
                              (let-values ([(dx dy) (uh-xy dh 0.0 0.0)])
                                (fl<= (dist2d sx sy dx dy) 10.5)))) ; physics: 11.0t detector aura minus 0.5t margin
                          (define cell-key
                            (list 'scan-cell (exact-round (fl/ sx 8.0)) (exact-round (fl/ sy 8.0)))) ; physics: 8.0t Scanner Sweep radius cell
                          (and near-squad-or-base?
                               (not already-detected?)
                               (point-in-budget-viewport? budget sx sy)
                               (> (- frame (hash-ref mode-last-ht0 cell-key -9999)) 224) ; physics: 10.0s (224f) active scan reveal duration
                               (list sx sy cell-key))))))
            (let ([impact (spine-scan-point fp effects frame mode-last-ht0)])
              (and impact
                   (if (point-in-budget-viewport? budget (car impact) (cdr impact))
                       (list (car impact) (cdr impact) 'spine-scan)
                       (begin
                         (hash-update! mode-last-ht0 'step-camera-requests
                                       (lambda (requests)
                                         (cons (camera-salience-request
                                                'home-defense (car impact) (cdr impact)
                                                1.06 #t 12) ; governor-param: emergency detection glance
                                               requests))
                                       '())
                         #f))))
            ;; Uphill fog-snapshot structure scan when ground vanguard / SiegeTankSieged sits <=14.5t
            ;; from a display-type=2 enemy structure with 0 live visible enemies in range for >=112f (240f area cd),
            ;; plus endgame hidden-base sweep scan when 0 live-visible enemy structures exist (frame >= 12000, OC >= 75e).
            (let* ([eg (frame-perception-enemy-all-grid fp)]
                   [ev (spatial-grid-entries eg)]
                   [ag (frame-perception-ally-all-grid fp)]
                   [uphill-fog-scan
                    (for/fold ([best #f] [bd 999.0] #:result best) ([i (in-range (spatial-grid-count eg))])
                      (define ee (vector-ref ev i))
                      (define eu (fp-entry-unit ee))
                      (if (not (and (fp-entry-bldg? ee) (enemy-hash-fog-snapshot? eu)))
                          (values best bd)
                          (let* ([bx (fp-entry-x ee)]
                                 [by (fp-entry-y ee)]
                                 [area-key (list 'uphill-fog-scan-area (exact-round (fl/ bx 10.0)) (exact-round (fl/ by 10.0)))] ; physics: 10.0t scan area bucket
                                 [stall-key (cons 'uphill-fog-stall area-key)]
                                 [seen-key (cons 'uphill-fog-seen area-key)]
                                 [vang-ae
                                  (for/fold ([bt #f] [bg #f] #:result (or bt bg))
                                            ([ae (in-list (fp-grid-query-radius ag bx by 14.5))]) ; physics: <=14.5t ground vanguard / Siege Tank distance
                                    (cond
                                      [(or (fp-entry-bldg? ae) (fp-entry-air? ae) (fp-entry-true-worker? ae) (not (fp-entry-combat? ae)))
                                       (values bt bg)]
                                      [(eq? (fp-entry-sym ae) 'siege-tank-sieged) (values ae bg)]
                                      [else (values bt (or bg ae))]))]
                                 [live-vis-near?
                                  (and vang-ae
                                       (fp-grid-ormap-within
                                        eg (fp-entry-x vang-ae) (fp-entry-y vang-ae) 14.5 ; physics: 14.5t live-visible target check
                                        (lambda (e2 _d2) (enemy-hash-live-visible? (fp-entry-unit e2)))
                                        #:include-bldgs? #t))])
                            (cond
                              [(or (not vang-ae) live-vis-near?)
                               (hash-remove! mode-last-ht0 stall-key)
                               (values best bd)]
                              [else
                               (define prev-seen (hash-ref mode-last-ht0 seen-key -9999))
                               (when (or (< frame prev-seen) (> (- frame prev-seen) 672)) ; pro-data: 30s stale stall window reset
                                 (hash-remove! mode-last-ht0 stall-key))
                               (hash-set! mode-last-ht0 seen-key frame)
                               (define s0 (hash-ref! mode-last-ht0 stall-key (lambda () frame)))
                               (define vu (fp-entry-unit vang-ae))
                               (define obs-idle (if (and (hash? vu) (exact-integer? (hash-ref vu 'sieged-idle-frames #f))) (hash-ref vu 'sieged-idle-frames 0) 0))
                               (define stalled-f (max obs-idle (max 0 (- frame s0))))
                               (define d-v (dist2d bx by (fp-entry-x vang-ae) (fp-entry-y vang-ae)))
                               (cond
                                 [(and (>= stalled-f 112) ; pro-data: >=112f (5.0s) blind uphill stall before Scanner Sweep
                                       (> (- frame (hash-ref mode-last-ht0 area-key -9999)) 240)) ; pro-data: 240f per-area uphill scan cooldown
                                  (if (point-in-budget-viewport? budget bx by)
                                      (if (fl< d-v bd) (values (list bx by area-key) d-v) (values best bd))
                                      (begin
                                        (hash-set! mode-last-ht0 'step-camera-requests
                                                   (cons (camera-salience-request sid bx by 0.96 #f 12)
                                                         (hash-ref mode-last-ht0 'step-camera-requests '())))
                                        (values best bd)))]
                                 [else (values best bd)])]))))]
                   [any-live-ebldg? (for/or ([i (in-range (spatial-grid-count eg))])
                                      (define ee (vector-ref ev i))
                                      (and (fp-entry-bldg? ee) (enemy-hash-live-visible? (fp-entry-unit ee))))]
                   [oc-en (to-fl (hash-ref ready-oc 'energy 0.0) 0.0)]
                   [cliff-siege-spot-scan
                    (let ([cs-pts
                           (append
                            (for/fold ([acc '()]) ([i (in-range (spatial-grid-count eg))])
                              (define ee (vector-ref ev i))
                              (define eu (fp-entry-unit ee))
                              (if (and (memq (fp-entry-sym ee) '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed))
                                       (not (enemy-hash-live-visible? eu)))
                                  (cons (cons (fp-entry-x ee) (fp-entry-y ee)) acc)
                                  acc))
                            (filter (lambda (p) (and (pair? p) (real? (car p)) (real? (cdr p)))) cliff-siege-pts)
                            (if (fl>= oc-en 100.0) ; physics: retain one emergency scan
                                (siege-sight-points fp) '()))])
                      (for/or ([pt (in-list cs-pts)])
                        (define sx0 (to-fl (car pt) cam-x))
                        (define sy0 (to-fl (cdr pt) cam-y))
                        (define area-key (list 'cliff-siege-scan-area (exact-round (fl/ sx0 10.0)) (exact-round (fl/ sy0 10.0))))
                        (define has-siege-breaker?
                          (fp-grid-ormap-within ag sx0 sy0 14.5
                                                (lambda (ae _d2)
                                                  (memq (fp-entry-sym ae) '(liberator liberator-ag siege-tank-sieged)))
                                                #:include-bldgs? #f))
                        (define has-sieged-now?
                          (fp-grid-ormap-within ag sx0 sy0 14.5
                                                (lambda (ae _d2)
                                                  (memq (fp-entry-sym ae) '(liberator-ag siege-tank-sieged)))
                                                #:include-bldgs? #f))
                        (define already-lit?
                          (or (for/or ([eff (in-list effects)] #:when (hash? eff))
                                (and (eq? (or (hash-ref eff 'type #f) (hash-ref eff 'sym 'unknown)) 'scanner-sweep)
                                     (fl<= (dist2d sx0 sy0 (to-fl (hash-ref eff 'x sx0) sx0) (to-fl (hash-ref eff 'y sy0) sy0)) 12.5)))
                              (fp-grid-ormap-within ag sx0 sy0 11.0
                                                    (lambda (ae _d2) (and (not (fp-entry-bldg? ae)) (fp-entry-air? ae)
                                                                          (not (memq (fp-entry-sym ae) '(liberator liberator-ag)))))
                                                    #:include-bldgs? #f)))
                        (and has-siege-breaker?
                             (not already-lit?)
                             (fl>= oc-en (if has-sieged-now? 50.0 100.0)) ; governor-param: 50e when already sieged, 100e proactive cliff spot
                             (> (- frame (hash-ref mode-last-ht0 area-key -9999)) 224) ; physics: 10.0s (224f) scan duration
                             (if (point-in-budget-viewport? budget sx0 sy0)
                                 (list sx0 sy0 area-key)
                                 (begin
                                   (hash-set! mode-last-ht0 'step-camera-requests
                                              (cons (camera-salience-request sid sx0 sy0 0.96 #f 12)
                                                    (hash-ref mode-last-ht0 'step-camera-requests '())))
                                   #f)))))]
                   [sweep-key (list 'scan-sweep-window (quotient frame 672))]) ; pro-data: 1 endgame sweep scan per 30s (672f)
              (or cliff-siege-spot-scan
                  uphill-fog-scan
                  (and (not any-live-ebldg?)
                       (>= frame 12000) ; pro-data: >=8:55 endgame sweep horizon
                       (fl>= (flmax (squad-view-supply squad-view) (fp-ally-army-supply fp)) 24.0) ; pro-data: >=24 total army supply sweep
                       (fl>= oc-en 75.0) ; governor-param: >=75 energy surplus OC scan threshold
                       (point-in-budget-viewport? budget cam-x cam-y)
                       (not (hash-has-key? mode-last-ht0 sweep-key))
                       (list cam-x cam-y sweep-key))))))
      (when target-stealth
        (define oc-id (uh-tag ready-oc))
        (define sx (first target-stealth))
        (define sy (second target-stealth))
        (define ckey (third target-stealth))
        (hash-set! mode-last-ht0 (cons oc-id 'scanner-sweep) frame)
        (hash-set! mode-last-ht0 ckey frame)
        (emit-batch!
         (tactical-command-batch 'cg-macro-th 'control-group #t
                                 'cast-point 'scanner-sweep
                                 (list oc-id) 0 sx sy #f)))))

  ;; Global Hotkey Pass 0b: Bound Oracle Pulsar Beam Off (2376, GLOBAL-HOTKEY-NONE-IDS) after >=100f idle dwell
  (when (> rem-off-batches 0)
    (define mode-ht0b (squad-ability-state-mode-last-frame-ht st))
    (for ([ce (in-list (frame-perception-ally-spellcasters fp))] #:when (> rem-off-batches 0))
      (define cu (if (fp-entry? ce) (fp-entry-unit ce) ce))
      (when (and (hash? cu) (eq? (uh-sym cu) 'oracle))
        (define cid (uh-tag cu))
        (define cbuffs (let ([v (hash-ref cu 'buffs '())]) (if (list? v) v '())))
        (define beam-on?
          (or (memq 'oracle-weapon cbuffs) (memq 'pulsar-beam cbuffs)
              (memv 99 cbuffs) (memv 56 cbuffs)))
        (cond
          [beam-on?
           (define on-since (hash-ref! mode-ht0b (cons cid 'oracle-beam-since) (lambda () frame)))
           (define prev-off-try (hash-ref mode-ht0b (cons cid 'oracle-beam-off-try) -9999)) ; physics: -9999 ready sentinel
           (define-values (ox oy) (uh-xy cu scx scy))
           (define near-gnd-e?
             (pair? (fp-grid-query-radius (frame-perception-enemy-ground-grid fp) ox oy 9.0))) ; physics: 9.0t beam engage window
           (cond
             [(and (not near-gnd-e?)
                   (>= frame prev-off-try)
                   (< (- frame prev-off-try) 8)) ; physics: 8f in-flight 2376 shutoff protection window
              (hash-set! acted-tags cid #t)]
             [(and (not near-gnd-e?)
                   (not (hash-has-key? acted-tags cid))
                   (>= (- frame on-since) 100) ; pro-data: >=100f idle beam shutoff dwell
                   (>= (- frame (if (< frame prev-off-try) -9999 prev-off-try)) 16)) ; physics: 16f retry debounce if deferred
              (when (emit-batch!
                     (tactical-command-batch (owner-sid-for cid) 'control-group #f
                                             'batch-ability-no-target 'pulsar-beam-off
                                             (list cid) 0 #f #f #f))
                (hash-set! mode-ht0b (cons cid 'oracle-beam-off-try) frame))])]
          [else
           (hash-remove! mode-ht0b (cons cid 'oracle-beam-since))
           (hash-remove! mode-ht0b (cons cid 'oracle-beam-off-try))]))))

  ;; Global Hotkey Pass 0c: Sync active Adept Shades (801) & Terminal Window Cancel (2594, GLOBAL-HOTKEY-NONE-IDS)
  (define live-adept-shades
    (if (frame-perception? fp)
        (sync-live-adept-shades! fp
                                 (squad-ability-state-mode-last-frame-ht st)
                                 (squad-ability-state-adept-shade-birth-ht st)
                                 frame)
        '()))
  ;; Only the squad with the active casters may steer or cancel their shades.
  ;; The cooldown table records which tags actually received the cast.
  (define shade-parents
    (and (pair? live-adept-shades)
         (let* ([modes (squad-ability-state-mode-last-frame-ht st)]
                [cast (hash-ref modes 'last-adept-shade-cast-frame #f)]
                [tracked? (and cast (<= 0 (- frame cast) 160))]) ; physics: shade lifetime
           (for/list ([tag (in-list (squad-view-unit-tags squad-view))]
                      #:when (if tracked?
                                 (equal? cast (hash-ref modes (cons tag 'adept-shade) #f))
                                 (let ([unit (fp-ally-unit-by-tag fp tag)])
                                   (and unit (eq? (uh-sym unit) 'adept)))))
             tag))))
  (define adept-shade-cancelled-this-step?
    (and (or (> rem-batches 0) (> rem-off-batches 0))
         (pair? shade-parents)
         (check-terminal-adept-shade-cancel!
          fp (squad-ability-state-mode-last-frame-ht st) squad-view budget frame
          live-adept-shades acted-tags emit-batch! owner-sid-for map-home-x map-home-y shade-parents
          (> rem-batches 0))))

  ;; Global Hotkey Pass 0d: Off-Screen Bound-CG NoTarget Reflexes (Sentry GS, SiegeTank, WidowMine, Lurker, ThorAP, Unroot, Prism, Overseer)
  (when (and (> rem-off-batches 0) (frame-perception? fp))
    (define mode-ht0d (squad-ability-state-mode-last-frame-ht st))
    (define sw-ht0d (squad-ability-state-mode-switch-last-frame-ht st))
    (void sw-ht0d)
    (when (> rem-off-batches 0)
      (pass-0d-offscreen-sentry-gs!
       fp claims squad-view budget frame cam-x cam-y effects
       resolved-batch-owner mode-ht0d acted-tags emit-batch! (lambda () rem-off-batches)))
    (when (> rem-off-batches 0)
      (pass-0d-offscreen-siege-and-mine!
       fp squad-view main-squad-view budget frame cam-x cam-y
       resolved-batch-owner mode-ht0d acted-tags emit-batch! (lambda () rem-off-batches)))
    (define fix0d? (fairplay-tactical-budget-camera-fixated? budget))
    (define eg-gnd0d (frame-perception-enemy-ground-grid fp))
    (define lurker-seismic0d? (lurker-seismic-spines-researched? ally-upgrades))
    (define lurker-talons0d?
      (for/or ([u (in-list ally-upgrades)])
        (or (memq u '(adaptive-talons digging-claws zerg-adaptive-talons))
            (memv u '(147 3709))))) ; physics: LotV Adaptive Talons upgrade IDs
    (define lurker-burrow-r0d
      (cond [lurker-seismic0d? LURKER-BURROW-UPGRADED-RANGE]
            [lurker-talons0d? LURKER-BURROW-TALONS-RANGE]
            [else LURKER-BURROW-BASE-RANGE]))
    (define offscreen-lurkers0d
      (for/fold ([acc '()] #:result (reverse acc)) ([ae (in-list (frame-perception-ally-combat-units fp))])
        (define lu (if (fp-entry? ae) (fp-entry-unit ae) ae))
        (define lid (if (hash? lu) (uh-tag lu) 0))
        (define lsym (if (hash? lu) (uh-sym lu) 'unknown))
        (cond
          [(or (<= lid 0)
               (hash-has-key? acted-tags lid)
               (not (memq lsym '(lurker lurker-mp)))
               (zerg-unit-burrowed? lu 'lurker-burrowed)
               (memq (resolved-batch-owner lid sid) '(detectors-support recon-scout))
               (< (- frame (hash-ref mode-ht0d lid -9999)) SIEGE-REENTER-DWELL-MIN-FRAMES)
               (< (- frame (hash-ref mode-ht0d (cons lid 'offscreen-unroot-try) -9999)) SIEGE-REENTER-DWELL-MIN-FRAMES)
               (< (- frame (hash-ref mode-ht0d (cons lid 'offscreen-burrow-try) -9999)) 16)) ; physics: 16f off-screen retry cd without locking on-screen burrow
           acc]
          [else
           (define-values (lx ly) (uh-xy lu cam-x cam-y))
           (define on-fix-vp? (and fix0d? (point-in-budget-viewport? budget lx ly)))
           (define ne-g (fp-grid-nearest eg-gnd0d lx ly 12.0)) ; physics: 12.0t ground enemy scan
           (define d-g (if ne-g (dist2d lx ly (fp-entry-x ne-g) (fp-entry-y ne-g)) 999.0))
           (if (and (not on-fix-vp?) (fl<= d-g lurker-burrow-r0d))
               (cons lid acc)
               acc)])))
    (when (pair? offscreen-lurkers0d)
      (define lurker-cg-ht (make-hasheq))
      (for ([lid (in-list (reverse offscreen-lurkers0d))])
        (define osid0 (resolved-batch-owner lid sid))
        (define osid (if (memq osid0 '(detectors-support recon-scout)) 'main-army osid0))
        (hash-set! lurker-cg-ht osid (cons lid (hash-ref lurker-cg-ht osid '()))))
      (for ([(lsid ltags) (in-hash lurker-cg-ht)] #:when (> rem-off-batches 0))
        (when (emit-batch!
               (tactical-command-batch lsid 'control-group #f
                                       'batch-ability-no-target 'lurker-burrow
                                       ltags 0 #f #f #f))
          (for ([lid (in-list ltags)] #:when (hash-has-key? acted-tags lid))
            (hash-set! mode-ht0d (cons lid 'offscreen-burrow-try) frame)))))
    (when (> rem-off-batches 0)
      (define-values (e-cap-air0d? e-muta-cnt0d)
        (for/fold ([cap? #f] [mc 0]) ([ee (in-list (frame-perception-enemy-combat-units fp))])
          (define es (if (fp-entry? ee) (fp-entry-sym ee) (uh-sym ee)))
          (values (or cap? (not (not (memq es '(battlecruiser carrier tempest brood-lord broodlord mothership)))))
                  (if (eq? es 'mutalisk) (+ mc 1) mc))))
      (when (and e-cap-air0d? (< e-muta-cnt0d 4)) ; pro-data: <4 Mutalisks favors High-Impact Payload vs capital air
        (define offscreen-thors0d
          (for/fold ([acc '()] #:result (reverse acc)) ([ae (in-list (frame-perception-ally-combat-units fp))])
            (define tu (if (fp-entry? ae) (fp-entry-unit ae) ae))
            (define tid (if (hash? tu) (uh-tag tu) 0))
            (define pf (max (hash-ref mode-ht0d tid -9999) (hash-ref sw-ht0d tid -9999)))
            (cond
              [(or (<= tid 0)
                   (hash-has-key? acted-tags tid)
                   (not (eq? (uh-sym tu) 'thor))
                   (memq (resolved-batch-owner tid sid) '(detectors-support recon-scout))
                   (and (>= frame pf) (< (- frame pf) UNIT-MODE-MORPH-DWELL-MIN-FRAMES))
                   (< (- frame (hash-ref mode-ht0d (cons tid 'offscreen-thor-try) -9999)) 16)) ; physics: 16f off-screen retry cd without 224f on-screen lock
               acc]
              [else
               (define-values (tx0 ty0) (uh-xy tu cam-x cam-y))
               (define on-fix-vp? (and fix0d? (point-in-budget-viewport? budget tx0 ty0)))
               (define close-gnd-cnt
                 (length (fp-grid-query-radius eg-gnd0d tx0 ty0 6.5))) ; physics: 6.5t close ground swarm guard
               (if (and (not on-fix-vp?) (< close-gnd-cnt 4)) ; physics: <4 close ground enemies safe for off-screen morph
                   (cons tid acc)
                   acc)])))
        (when (pair? offscreen-thors0d)
          (define thor-cg-ht (make-hasheq))
          (for ([tid (in-list (reverse offscreen-thors0d))])
            (define osid0 (resolved-batch-owner tid sid))
            (define osid (if (memq osid0 '(detectors-support recon-scout)) 'main-army osid0))
            (hash-set! thor-cg-ht osid (cons tid (hash-ref thor-cg-ht osid '()))))
          (for ([(tsid ttags) (in-hash thor-cg-ht)] #:when (> rem-off-batches 0))
            (when (emit-batch!
                   (tactical-command-batch tsid 'control-group #f
                                           'batch-ability-no-target 'morph-thor-high-impact
                                           ttags 0 #f #f #f))
              (for ([tid (in-list ttags)] #:when (hash-has-key? acted-tags tid))
                (hash-set! mode-ht0d (cons tid 'offscreen-thor-try) frame)))))))
    (when (> rem-off-batches 0)
      ;; The current camera can belong to a different squad. With an owner
      ;; lookup this pass still selects the main army, so use its orders.
      (pass-0d-offscreen-unroot!
       fp (or (and owner-lookup main-squad-view) squad-view)
       budget frame cam-x cam-y map-home-x map-home-y map-enemy-x map-enemy-y
       push-target-xy breach-target-xy known-enemy-pts owner-lookup mode-ht0d sw-ht0d acted-tags emit-batch!
       (lambda () rem-off-batches)
       (lurker-weapon-range lurker-seismic0d?) effects
       owm-enemy-staleness-sec
       (squad-ability-state-mode-tracker st)))
    (when (> rem-off-batches 0)
      (pass-0d-offscreen-prism-phase!
       fp squad-view main-squad-view budget frame cam-x cam-y map-home-x map-home-y map-enemy-x map-enemy-y
       push-target-xy harass-anchor-xy owner-lookup resolved-batch-owner mode-ht0d sw-ht0d acted-tags emit-batch!
       (lambda () rem-off-batches)))
    (when (> rem-off-batches 0)
      (pass-0d-offscreen-overseer-changeling!
       fp claims squad-view budget frame cam-x cam-y
       resolved-batch-owner mode-ht0d acted-tags emit-batch! (lambda () rem-off-batches))))

  (cond
    [(or (not (fairplay-tactical-budget-camera-fixated? budget))
         (<= rem-batches 0))
     (values (reverse batches-rev) acted-tags)]
    [else
     ;; The support pass includes casters at other fights. Use the same
     ;; frame grid for their targets without querying an unbounded radius.
     (define enemy-grid (frame-perception-enemy-all-grid fp))
     (define vp-enemy-entries
       (if global?
           (for/list ([e (in-vector (spatial-grid-entries enemy-grid) 0 (spatial-grid-count enemy-grid))]
                      #:when (enemy-hash-live-visible? (fp-entry-unit e)))
             e)
           (fp-grid-query-radius enemy-grid cam-x cam-y 22.0))) ; physics: 22t active viewport threat scan
     (define sq-enemy-entries
       (if (or global? (fl<= (dist2d cam-x cam-y scx scy) 6.0))
           '()
           (fp-grid-query-radius (frame-perception-enemy-all-grid fp) scx scy 18.0)))
     (define seen-e (make-hasheqv))
     (define local-enemy-entries
       (for/fold ([acc '()]) ([ee (in-list (append vp-enemy-entries sq-enemy-entries))])
         (define etag (fp-entry-tag ee))
         (if (and (> etag 0) (hash-has-key? seen-e etag))
             acc
             (begin (when (> etag 0) (hash-set! seen-e etag #t))
                    (cons ee acc)))))
     (define enemy-units
       (for/list ([ee (in-list local-enemy-entries)] #:when (not (fp-entry-bldg? ee)))
         (fp-entry-unit ee)))
     (define enemy-bldgs
       (for/list ([ee (in-list local-enemy-entries)] #:when (fp-entry-bldg? ee))
         (fp-entry-unit ee)))
     ;; Gather all friendly structures (for Armory check, Viper Consume, Battery/Bunker context)
     (define ally-all-g (frame-perception-ally-all-grid fp))
     (define ally-all-v (spatial-grid-entries ally-all-g))
     (define ally-bldgs
       (for/fold ([acc '()]) ([i (in-range (spatial-grid-count ally-all-g))])
         (define ae (vector-ref ally-all-v i))
         (if (and (fp-entry-bldg? ae)
                  (not (memq (fp-entry-sym ae) '(creep-tumor creep-tumor-burrowed creep-tumor-queen))))
             (cons (fp-entry-unit ae) acc)
             acc)))
     (define armory-ready?
       (for/or ([b (in-list ally-bldgs)] #:when (hash? b))
         (and (eq? (uh-sym b) 'armory)
              (fl>= (to-fl (hash-ref b 'build-progress 1.0) 1.0) 0.999))))

     (define (nearest-enemy-dist-to ux uy)
       (define ne (fp-grid-nearest (frame-perception-enemy-all-grid fp) ux uy 28.0)) ; physics: 28.0t covers 26.5t TvT leapfrog horizon
       (if ne (dist2d ux uy (fp-entry-x ne) (fp-entry-y ne)) 999.0))

     (define (nearest-ground-enemy-dist-to ux uy)
       (define ne-g (fp-grid-nearest (frame-perception-enemy-ground-grid fp) ux uy 28.0)) ; physics: 28.0t covers 26.5t TvT leapfrog horizon
       (define d-g (if ne-g (dist2d ux uy (fp-entry-x ne-g) (fp-entry-y ne-g)) 999.0))
       (for/fold ([md d-g]) ([eb (in-list enemy-bldgs)] #:when (and (hash? eb) (not (uh-flying? eb))))
         (let-values ([(bx by) (uh-xy eb ux uy)])
           (flmin md (dist2d ux uy bx by)))))

     ;; W53-P1-4: Compute min-enemy-dist over onscreen-units with one bbox-filtered enemy scan
     (define min-enemy-dist
       (if (null? onscreen-units)
           999.0
           (let ()
             (define no (length onscreen-units))
             (define ox-fv (make-flvector no 0.0))
             (define oy-fv (make-flvector no 0.0))
             (define mnx 1e9) (define mxx -1e9) (define mny 1e9) (define mxy -1e9)
             (for ([i (in-range no)] [u (in-list onscreen-units)])
               (define-values (ux uy) (uh-xy u cam-x cam-y))
               (flvector-set! ox-fv i ux)
               (flvector-set! oy-fv i uy)
               (when (fl< ux mnx) (set! mnx ux)) (when (fl> ux mxx) (set! mxx ux))
               (when (fl< uy mny) (set! mny uy)) (when (fl> uy mxy) (set! mxy uy)))
             (define eg-me (frame-perception-enemy-all-grid fp))
             (define ev-me (spatial-grid-entries eg-me))
             (define en-me (spatial-grid-count eg-me))
             (define bx0 (fl- mnx 28.0)) (define bx1 (fl+ mxx 28.0)) ; physics: 28.0t scan horizon
             (define by0 (fl- mny 28.0)) (define by1 (fl+ mxy 28.0))
             (define md 28.0001)
             (define md2 784.0056)
             (for ([i (in-range en-me)])
               (define ee (vector-ref ev-me i))
               (define ex (fp-entry-x ee))
               (define ey (fp-entry-y ee))
               (when (and (fl>= ex bx0) (fl<= ex bx1) (fl>= ey by0) (fl<= ey by1))
                 (for ([oi (in-range no)])
                   (define dx (fl- ex (flvector-ref ox-fv oi)))
                   (when (fl< (flabs dx) md)
                     (define dy (fl- ey (flvector-ref oy-fv oi)))
                     (when (fl< (flabs dy) md)
                       (define d2 (fl+ (fl* dx dx) (fl* dy dy)))
                       (when (fl< d2 md2)
                         (set! md2 d2)
                         (set! md (flsqrt d2))))))))
             (if (fl<= md 28.0) md 999.0))))

     (define (effect-friendly-alliance? eff)
       (or (eq? (hash-ref eff 'friendly? #f) #t)
           (let ([al (hash-ref eff 'alliance #f)])
             (or (eqv? al 1) (eq? al 'self) (eq? al 'ally)
                 (equal? al "Self") (equal? al "Ally")))))

     (define (hostile-aoe-hazard-near-transport? trx try)
       (or (for/or ([eff (in-list effects)] #:when (hash? eff))
             (define et (or (hash-ref eff 'type #f) (hash-ref eff 'sym 'unknown)))
             (and (memq et '(psi-storm purification-nova corrosive-bile nuke-persistent
                             liberator-defender-zone liberator-defender-zone-setup
                             emp-round fungal-growth))
                  (not (effect-friendly-alliance? eff))
                  (let ([ex (to-fl (hash-ref eff 'x trx) trx)]
                        [ey (to-fl (hash-ref eff 'y try) try)])
                    (fl<= (dist2d trx try ex ey) 4.0)))) ; physics: <= 4.0t hostile AoE hazard emergency dump radius
           (for/or ([eu (in-list enemy-units)] #:when (hash? eu))
             (and (eq? (uh-sym eu) 'disruptor-phased)
                  (let-values ([(ex ey) (uh-xy eu trx try)])
                    (fl<= (dist2d trx try ex ey) 4.0)))))) ; physics: <= 4.0t hostile Purification Nova dump radius

     (define deferred-repair-dirs '())
     (define deferred-repair-trial #f)

     ;; A0. Fleet Transport, Cliff Elevator, Backswing Juggle, HT Storm-Bus, Dropperlord & Nydus/Counter-Nydus
     (step-pass-a0-transport-and-nydus!
      st fp squad-view main-squad-view budget oledger
      sid frame cam-x cam-y map-home-x map-home-y map-nat-x map-nat-y map-enemy-x map-enemy-y
      push-target-xy harass-anchor-xy drop-objective effects ally-all-g ally-all-v local-enemy-entries
      onscreen-units enemy-units enemy-bldgs live-combat
      owner-lookup owner-sid-for nearest-enemy-dist-to hostile-aoe-hazard-near-transport?
      acted-tags step-commanded-tags emit-batch! (lambda () rem-batches) (lambda () rem-off-batches))

     ;; A0b (deferred after combat passes): Low-Priority On-Screen Defensive Structures & SCV Auto-Repair
     (define (run-low-priority-a0b!)
     (when (and (> rem-batches 0)
                (not (and (frame-perception? fp)
                          (memq (frame-perception-race fp) '(Zerg Protoss))))) ; sc2-constant: Depots, Bunkers, and SCV repair are Terran-only
       (define mode-ht-bldg (squad-ability-state-mode-last-frame-ht st))
       ;; Pass A0b-1: Urgent Ramp Raise & 22t/14t Bunker Garrison (before non-urgent depot lower)
       (for ([b (in-list ally-bldgs)] #:when (and (> rem-batches 0) (hash? b)))
         (define bsym (uh-sym b))
         (when (memq bsym '(supply-depot-lowered bunker))
           (define bid (uh-tag b))
           (define-values (bx by) (uh-xy b cam-x cam-y))
           (when (and (> bid 0)
                      (not (hash-has-key? acted-tags bid))
                      (point-in-budget-viewport? budget bx by))
             (cond
               [(and (eq? bsym 'supply-depot-lowered)
                     (depot-threat-near? fp bx by)
                     (> (- frame (hash-ref mode-ht-bldg (cons bid 'depot-mode) -9999)) 24)) ; pro-data: 24f depot toggle debounce
                (hash-set! mode-ht-bldg (cons bid 'depot-mode) frame)
                (emit-batch!
                 (tactical-command-batch sid 'viewport-type-click #t
                                         'batch-ability-no-target 'morph-supply-depot-raise
                                         (list bid) 0 #f #f #f))]
               [(and (eq? bsym 'bunker)
                     (fl>= (uh-progress b) 0.999)
                     (< (to-fl (hash-ref b 'cargo-space-taken 0) 0.0) 4.0) ; physics: SC2 Bunker 4-cargo capacity
                     (fl<= (nearest-enemy-dist-to bx by) 22.0)) ; physics: 22.0t proactive bunker garrison threat radius
                (define rem-cargo (fl- 4.0 (to-fl (hash-ref b 'cargo-space-taken 0) 0.0)))
                (define bio-cands
                  (sort (filter (lambda (u)
                                  (define utag (uh-tag u))
                                  (define usym (uh-sym u))
                                  (define ucargo (if (eq? usym 'marauder) 2.0 1.0)) ; physics: Marauder 2 cargo, Marine 1 cargo
                                  (and (not (hash-has-key? acted-tags utag))
                                       (memq usym '(marine marauder))
                                       (fl<= ucargo rem-cargo)
                                       (let-values ([(ux uy) (uh-xy u bx by)])
                                         (fl<= (dist2d ux uy bx by) 14.0)))) ; physics: 14.0t bunker garrison pull radius
                                onscreen-units)
                        <
                        #:key (lambda (u) (let-values ([(ux uy) (uh-xy u bx by)]) (dist2d ux uy bx by)))))
                (when (pair? bio-cands)
                  (define near-bio (car bio-cands))
                  (when (emit-batch!
                         (tactical-command-batch sid 'single-caster #t
                                                 'cast-unit 'bunker-load
                                                 (list bid) (uh-tag near-bio) #f #f #f))
                    (hash-set! acted-tags (uh-tag near-bio) #t)))]
               [else (void)]))))
       (define (run-non-urgent-bldg-a0b!)
         (for ([b (in-list ally-bldgs)] #:when (and (> rem-batches 0) (hash? b)))
           (define bsym (uh-sym b))
           (when (eq? bsym 'supply-depot)
             (define bid (uh-tag b))
             (define-values (bx by) (uh-xy b cam-x cam-y))
             (when (and (> bid 0)
                        (not (hash-has-key? acted-tags bid))
                        (point-in-budget-viewport? budget bx by)
                        (depot-safe-to-lower? fp bx by)
                        (> (- frame (hash-ref mode-ht-bldg (cons bid 'depot-mode) -9999)) 24)) ; pro-data: 24f depot toggle debounce
               (hash-set! mode-ht-bldg (cons bid 'depot-mode) frame)
               (emit-batch!
                (tactical-command-batch sid 'viewport-type-click #t
                                        'batch-ability-no-target 'morph-supply-depot-lower
                                        (list bid) 0 #f #f #f))))))
       (define (enemy-combat-val-within bx0 by0 r0)
         (for/fold ([cnt 0] [val 0.0])
                   ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) bx0 by0 r0))])
           (define esym (fp-entry-sym ee))
           (if (or (fp-entry-bldg? ee)
                   (memq esym '(scv probe drone drone-burrowed overlord observer)))
               (values cnt val)
               (values (+ cnt 1)
                       (fl+ val (exact->inexact (+ (sc2-min-cost esym 50) (sc2-gas-cost esym 0))))))))
       (define (scv-walking-to-pt? su px py)
         (or (and (equal? (hash-ref su 'order-ability-id 0) 16)
                  (real? (hash-ref su 'order-target-x #f))
                  (real? (hash-ref su 'order-target-y #f))
                  (fl<= (dist2d px py (to-fl (hash-ref su 'order-target-x 0.0) 0.0)
                                      (to-fl (hash-ref su 'order-target-y 0.0) 0.0))
                        5.5)) ; physics: <=5.5t Bunker pre-stage arrival radius
             (for/or ([o (in-list (let ([v (hash-ref su 'orders '())]) (if (list? v) v '())))])
               (and (hash? o)
                    (equal? (hash-ref o 'ability-id 0) 16)
                    (real? (hash-ref o 'target-x #f))
                    (real? (hash-ref o 'target-y #f))
                    (fl<= (dist2d px py (to-fl (hash-ref o 'target-x 0.0) 0.0)
                                        (to-fl (hash-ref o 'target-y 0.0) 0.0))
                          5.5)))))
       (define (scv-pullable? su sid0)
         (define ow (and owner-lookup (> sid0 0) (owner-lookup sid0)))
         (define top-ab (let ([v (hash-ref su 'order-ability-id 0)]) (if (exact-integer? v) v 0)))
         (and (> sid0 0)
              (or (not ow) (eq? ow sid))
              (not (hash-has-key? acted-tags sid0))
              (not (eq? (hash-ref su 'has-build-order? #f) #t))
              (not (<= 318 top-ab 333))
              (not (hash-has-key? repair-crews sid0))
              (not (memv top-ab '(168 316 3685)))
              (fl>= (to-fl (hash-ref su 'hp 45.0) 45.0) 25.0) ; physics: >=25 HP healthy SCV floor
              (not (for/or ([o (in-list (let ([v (hash-ref su 'orders '())]) (if (list? v) v '())))])
                     (define aid (if (hash? o) (hash-ref o 'ability-id 0) 0))
                     (or (<= 318 aid 333) (memv aid '(168 316 3685)))))))
       ;; Pass A0b-2: Proactive (<=15.0t Bunker threat) & Reactive SCV auto-repair (20.0t pull radius, 4..5 SCVs)
       (when (> rem-batches 0)
         ;; The same target can come up for group repair, staging and single casts.
         (define exposure (make-hasheqv))
         (define (safe-site? u x y)
           (not (hash-ref! exposure (uh-tag u) (lambda () (exposed-repair-site? fp u x y)))))
         (define repair-cands
           (append
            (for/fold ([acc '()]) ([b (in-list ally-bldgs)] #:when (hash? b))
              (define bsym (uh-sym b))
              (define-values (bx by) (uh-xy b cam-x cam-y))
              (define hpf (uh-hp-frac b))
              (define in-strict-vp?
                (unit-click-in-view? budget bx by 11.5 7.5)) ; physics: strict 24x16 viewport y half-span
              (cond
                [(or (not in-strict-vp?)
                     (fl< (uh-progress b) 0.999)
                     (point-near-active-nuke? bx by 12.0)) ; physics: 12.0t Nuke keep-out blocks SCV structure repair
                 acc]
                [(eq? bsym 'bunker)
                 (define-values (ec15 _ev15) (enemy-combat-val-within bx by 15.0)) ; physics: 15.0t proactive Bunker repair trigger
                 (if (and (or (fl< hpf 0.999) (> ec15 0)) (safe-site? b bx by))
                     (cons (cons (if (> ec15 0) (fl- hpf 1.0) hpf) b) acc)
                     acc)]
                [(eq? bsym 'planetary-fortress)
                 (define-values (ec15 _ev15) (enemy-combat-val-within bx by 15.0))
                 (if (and (or (fl< hpf 0.95) (and (fl< hpf 0.999) (> ec15 0)))
                          (safe-site? b bx by))
                     (cons (cons (if (> ec15 0) (fl- hpf 0.5) hpf) b) acc)
                     acc)]
                [(and (eq? bsym 'missile-turret) (fl< hpf 0.999) (safe-site? b bx by)) ; physics: damaged Turret
                 (cons (cons hpf b) acc)]
                [else acc]))
            (for/fold ([acc '()]) ([u (in-list onscreen-units)])
              (define hpf (uh-hp-frac u))
              (define usym (uh-sym u))
              (define-values (ux0 uy0) (uh-xy u cam-x cam-y))
              (if (and (memq usym '(thor thor-ap siege-tank siege-tank-sieged battlecruiser))
                       (or (not (eq? usym 'battlecruiser)) (null? enemy-units))
                       (not (point-near-active-nuke? ux0 uy0 12.0)) ; physics: 12.0t Nuke keep-out blocks SCV mech repair
                       (fl< hpf 0.85) ; physics: <85% HP damaged ground mech
                       (safe-site? u ux0 uy0))
                  (cons (cons hpf u) acc)
                  acc))))
         (define repair-target
           (and (pair? repair-cands)
                (cdr (argmin car repair-cands))))
         (when repair-target
           (define rtid (uh-tag repair-target))
           (define rsym (uh-sym repair-target))
           (define-values (rx ry) (uh-xy repair-target cam-x cam-y))
           (define pull-r
             (if (memq rsym '(bunker planetary-fortress missile-turret)) 20.0 12.0)) ; physics: 20.0t structure SCV pull radius
           (define-values (_ec15 r-ev15) (enemy-combat-val-within rx ry 15.0))
           (define max-repairers
             (cond
               [(eq? rsym 'bunker)
                (if (fl>= r-ev15 200.0) 5 4)] ; pro-data: 4..5 SCVs (5 when >=200 enemy combat val within 15.0t)
               [(eq? rsym 'planetary-fortress)
                (if (fl>= r-ev15 250.0) 5 4)] ; pro-data: 4..5 SCVs on Planetary Fortress
               [else 3])) ; governor-param: up to 3 SCVs on mobile mech/turret
           (define near-scv-entries
             (sort (fp-grid-query-radius ally-all-g rx ry pull-r)
                   <
                   #:key (lambda (ae) (dist2d rx ry (fp-entry-x ae) (fp-entry-y ae)))))
           (define already-rep (spell-unit-claim-count claims 'repair rtid frame))
           (define need-rep (max 0 (- max-repairers already-rep)))
           (define repair-scvs
             (for/fold ([acc '()]) ([ae (in-list near-scv-entries)])
               (define su (fp-entry-unit ae))
               (define sid0 (uh-tag su))
               (if (and (< (length acc) need-rep)
                        (eq? (fp-entry-sym ae) 'scv)
                        (scv-pullable? su sid0)
                        (let-values ([(sx sy) (uh-xy su rx ry)])
                          (and (point-in-budget-viewport? budget sx sy)
                               (not (melee-blocks-repair? fp sx sy rsym rx ry)))))
                   (cons sid0 acc)
                   acc)))
           (when (and (pair? repair-scvs)
                      (emit-batch!
                       (tactical-command-batch sid 'viewport-box #t
                                               'cast-unit 'repair
                                               (reverse repair-scvs) rtid rx ry #f)))
             (for ([tag (in-list repair-scvs)] #:when (hash-has-key? acted-tags tag))
               (spell-claim-unit?! claims 'repair rtid frame 16 ; governor-param: same retry as single repairs
                                   #:caster-tag tag #:max-casters max-repairers))))
         ;; Pre-stage Main SCVs via minimap move when an off-screen Bunker/PF <=34t lacks >=4 local SCVs
         (when (> rem-batches 0)
           (for ([b (in-list ally-bldgs)] #:when (and (> rem-batches 0) (hash? b)))
             (define bsym (uh-sym b))
             (define-values (bx by) (uh-xy b cam-x cam-y))
             (when (and (memq bsym '(bunker planetary-fortress))
                        (fl>= (uh-progress b) 0.999)
                        (not (point-near-active-nuke? bx by 12.0)) ; physics: 12.0t Nuke keep-out blocks SCV pre-stage
                        (or global? (fl<= (dist2d cam-x cam-y bx by) 34.0))) ; physics: SCV pull span
               (define-values (ec18 ev18) (enemy-combat-val-within bx by 15.0)) ; physics: 15.0t Bunker proactive SCV pull
               (when (and (or (fl< (uh-hp-frac b) 0.999) (> ec18 0)) (safe-site? b bx by))
                 (define req-rep (if (fl>= ev18 125.0) 5 4)) ; pro-data: pull 5 SCVs against Armored/multi-unit pressure
                 (define btag (uh-tag b))
                 (define scv34 (fp-grid-query-radius ally-all-g bx by 34.0))
                 (define ready-or-walking
                   (for/sum ([ae (in-list scv34)])
                     (define su (fp-entry-unit ae))
                     (if (and (eq? (fp-entry-sym ae) 'scv)
                              (not (set-member? evacuating-workers (uh-tag su)))
                              (or (and (fl<= (flabs (fl- (fp-entry-x ae) bx)) 8.5) ; physics: <=8.5t guaranteed co-screen x span around Bunker
                                       (fl<= (flabs (fl- (fp-entry-y ae) by)) 5.5)) ; physics: <=5.5t guaranteed co-screen y span around Bunker
                                  (eqv? (hash-ref repair-crews (uh-tag su) #f) btag)
                                  (scv-walking-to-pt? su bx by)))
                         1 0)))
                 (define need-stage (max 0 (- req-rep ready-or-walking)))
                 (when (> need-stage 0)
                   (define stage-scvs
                     (for/fold ([acc '()]) ([ae (in-list scv34)])
                       (define su (fp-entry-unit ae))
                       (define sid0 (uh-tag su))
                       (if (and (< (length acc) need-stage)
                                (eq? (fp-entry-sym ae) 'scv)
                                (scv-pullable? su sid0)
                                (not (scv-walking-to-pt? su bx by))
                                (let-values ([(sx sy) (uh-xy su cam-x cam-y)])
                                  (point-in-budget-viewport? budget sx sy)))
                           (cons sid0 acc)
                           acc)))
                   (when (pair? stage-scvs)
                     (emit-batch!
                      (tactical-command-batch sid 'viewport-box #f
                                              'batch-move 'move
                                              (reverse stage-scvs) 0 bx by #f))))))))
         ;; Also run any deferred E2 SCV repair directives after high-impact combat casts
         (when (and (> rem-batches 0) (pair? deferred-repair-dirs) deferred-repair-trial)
           (for ([rd (in-list deferred-repair-dirs)] #:when (> rem-batches 0))
             (define cid (spell-directive-caster-tag rd))
             (define ttag (spell-directive-target-tag rd))
             (define te-u (or (fp-ally-unit-by-tag fp ttag) (fp-enemy-unit-by-tag fp ttag)))
             (define combat-airborne-rep?
               (and te-u (pair? enemy-units)
                    (memq (uh-sym te-u) '(medivac liberator liberator-ag))))
             (when (and (> cid 0) (> ttag 0) (not (hash-has-key? acted-tags cid))
                        ;; The group pass already counted active repairers and
                        ;; filled the available slots for this target.
                        (not (and repair-target (= ttag (uh-tag repair-target))))
                        (not combat-airborne-rep?)
                        te-u
                        (let-values ([(tx0 ty0) (uh-xy te-u cam-x cam-y)])
                          (and (not (point-near-active-nuke? tx0 ty0 12.0)) ; physics: 12.0t Nuke keep-out
                               (point-in-budget-viewport? budget tx0 ty0)
                               (safe-site? te-u tx0 ty0))))
               (when (emit-batch!
                      (tactical-command-batch (owner-sid-for cid) 'single-caster #t
                                              'cast-unit 'repair
                                              (list cid) ttag #f #f #f))
                 (commit-admitted-spell-directive! claims deferred-repair-trial rd frame)))))
         (run-non-urgent-bldg-a0b!))))

     ;; A0c-guard: Protect units actively executing a short bypass walk BEFORE combat passes
     (let ([prog-ht (squad-ability-kinematic-progress-ht st)]
           [mode-ht-kw (squad-ability-state-mode-last-frame-ht st)])
       ;; Periodically prune dead tags from `prog-ht`
       (when (and (frame-perception? fp)
                  (> (- frame (hash-ref mode-ht-kw 'kinematic-last-prune -9999)) 120)) ; governor-param: 120f dead-tag GC cadence
         (hash-set! mode-ht-kw 'kinematic-last-prune frame)
         (for ([k (in-list (hash-keys prog-ht))])
           (unless (fp-ally-unit-by-tag fp k)
             (hash-remove! prog-ht k))))
       (for ([u (in-list onscreen-units)])
         (define uid (uh-tag u))
         (define hold-rec (and (> uid 0) (hash-ref mode-ht-kw (cons uid 'kinematic-bypass) #f)))
         (when (and (vector? hold-rec) (= (vector-length hold-rec) 3))
           (define hbx (vector-ref hold-rec 0))
           (define hby (vector-ref hold-rec 1))
           (define h-until (vector-ref hold-rec 2))
           (define-values (ux uy) (uh-xy u cam-x cam-y))
           (cond
             [(and (< frame h-until)
                   (fl<= (uh-weapon-cd-frames u) 0.05) ; physics: release hold immediately once weapon engages
                   (fl> (nearest-enemy-dist-to ux uy)
                        (if (ravager-bile-ready-unchanneled? st oledger u frame) 10.5 6.5)) ; physics: release Ravager <=10.5t for 9.0t Bile volley
                   (fl> (dist2d ux uy hbx hby) KINEMATIC-WATCHDOG-MIN-PROGRESS-TILES))
              (hash-set! acted-tags uid #t)]
             [else
              (hash-remove! mode-ht-kw (cons uid 'kinematic-bypass))]))))

     (define (run-watchdog-a0c!)
       (let ([prog-ht (squad-ability-kinematic-progress-ht st)]
             [mode-ht-kw (squad-ability-state-mode-last-frame-ht st)])
       ;; Evaluate stuck progress across unacted on-screen units
       (when (> rem-batches 0)
         (define hw-kw (flmax 5.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-w budget)) 1.5))) ; physics: 1.5t safe screen margin
         (define hh-kw (flmax 4.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-h budget)) 1.5))) ; physics: 1.5t safe screen margin
         (define stuck-hits '())
         (for ([u (in-list onscreen-units)]
               #:when (and (not (hash-has-key? acted-tags (uh-tag u)))
                           (not (and (memq (uh-sym u) '(scv probe drone drone-burrowed))
                                     (not (and owner-lookup (owner-lookup (uh-tag u))))))))
           (define bp (step-unit-kinematic-watchdog! prog-ht u frame #:fp fp #:oledger oledger))
           (when bp
             (set! stuck-hits (cons (list u (car bp) (cdr bp)) stuck-hits))))
         (when (pair? stuck-hits)
           (define first-hit (car (reverse stuck-hits)))
           (define raw-bx (second first-hit))
           (define raw-by (third first-hit))
           (define bx (flmax (fl- cam-x hw-kw) (flmin (fl+ cam-x hw-kw) raw-bx)))
           (define by (flmax (fl- cam-y hh-kw) (flmin (fl+ cam-y hh-kw) raw-by)))
           (when (point-in-budget-viewport? budget bx by)
             (define primary-u (first first-hit))
             (define primary-sid (owner-sid-for (uh-tag primary-u)))
             (define-values (pux puy) (uh-xy primary-u cam-x cam-y))
             (define same-sid-stuck-tags
               (for/list ([sh (in-list (reverse stuck-hits))]
                          #:when (eq? (owner-sid-for (uh-tag (first sh))) primary-sid))
                 (uh-tag (first sh))))
             ;; When 1..3 units in a >=4-unit combat squad jam at a choke/corner, include adjacent (<=6.0t)
             ;; unacted squadmates up to 4 tags so rear-pushing traffic clears and FP-8b batch size >= 4 holds!
             (define batch-tags
               (if (and (< (length same-sid-stuck-tags) 4) ; pro-data: >=4-unit human box-click cohort target
                        (not (eq? primary-sid 'detectors-support)))
                   (let* ([need (- 4 (length same-sid-stuck-tags))]
                          [adj-cands
                           (sort
                            (filter (lambda (u0)
                                      (define t0 (uh-tag u0))
                                      (and (> t0 0)
                                           (not (memv t0 same-sid-stuck-tags))
                                           (not (hash-has-key? acted-tags t0))
                                           (eq? (owner-sid-for t0) primary-sid)
                                           (fl<= (uh-weapon-cd-frames u0) 0.05)
                                           (let-values ([(ux0 uy0) (uh-xy u0 pux puy)])
                                             (fl<= (dist2d ux0 uy0 pux puy) 6.0)))) ; physics: 6.0t rear-jam adjacency
                                    onscreen-units)
                            <
                            #:key (lambda (u0)
                                    (let-values ([(ux0 uy0) (uh-xy u0 pux puy)])
                                      (dist2d ux0 uy0 pux puy))))]
                          [extra-tags (map uh-tag (take adj-cands (min need (length adj-cands))))])
                     (append same-sid-stuck-tags extra-tags))
                   same-sid-stuck-tags))
             (when (emit-batch!
                    (tactical-command-batch primary-sid 'viewport-box #t
                                            'batch-move 'move
                                            batch-tags 0 bx by #f))
               (for ([tid (in-list batch-tags)])
                 (hash-set! mode-ht-kw (cons tid 'kinematic-bypass)
                            (vector bx by (+ frame KINEMATIC-BYPASS-HOLD-FRAMES))))))))))

     ;; Execute High-Impact Combat Abilities (D Disruptor, E2 Spellcasters, E1 Blink, C Archon) FIRST!
     (define (run-stim-modes-and-low-priority!)
     (define mode-last-ht (squad-ability-state-mode-last-frame-ht st))
     ;; A. W56-P0-2 Gated Batched Stimpack:
     ;;    - NEVER in 'stage (only active 'commit <=11.0t or lethal pursuit 'retreat <=8.0t vs real enemy combat!)
     ;;    - Strictly non-Stimmed Marines/Marauders, HP >= 45% (>20 HP Marine / >50 HP Marauder)
     ;;    - 120f (~5.4s) squad-level re-cast cadence unless >=40% of active Bio cohort is un-Stimmed!
     (define stim-known?
       (not (not (or (memq 'stimpack ally-upgrades) (memq 'stim ally-upgrades)))))
     (when (and (> rem-batches 0)
                (memq sstate '(commit retreat))
                stim-known?
                (fl<= min-enemy-dist STIMPACK-TRIGGER-RANGE))
       (define stim-ht (squad-ability-state-stim-until-ht st))
       (define eg-stim (frame-perception-enemy-all-grid fp))
       (define stim-engage-r
         (if (eq? sstate 'retreat) STIMPACK-RETREAT-PURSUIT-RANGE STIMPACK-TRIGGER-RANGE))
       (define-values (active-bio-total active-bio-unstimmed eligible-rev)
         (for/fold ([tot 0] [unst 0] [eligible '()]) ([u (in-list onscreen-units)])
           (define t (uh-tag u))
           (define sym (uh-sym u))
           (if (and (> t 0)
                    (not (hash-has-key? support-set t))
                    (memq sym '(marine marauder))
                    (let-values ([(ux uy) (uh-xy u cam-x cam-y)])
                      (fp-grid-ormap-within eg-stim ux uy stim-engage-r
                                            (lambda (ee _d2) (real-enemy-combat-fp-entry? ee))
                                            #:include-bldgs? #f)))
               (let ([unstimmed? (and (not (fp-stim-active? u))
                                      (>= frame (hash-ref stim-ht t -9999)))])
                 (values (+ tot 1)
                         (if unstimmed? (+ unst 1) unst)
                         (if (and unstimmed?
                                  (not (hash-has-key? acted-tags t))
                                  (uh-stim-hp-ok? u sym))
                             (cons u eligible)
                             eligible)))
               (values tot unst eligible))))
       (define last-squad-stim-f (hash-ref mode-last-ht (cons sid 'stim-last-frame) -9999))
       (define squad-cadence-ok?
         (or (< frame last-squad-stim-f)
             (>= (- frame last-squad-stim-f) STIMPACK-SQUAD-RECAST-CADENCE-FRAMES)))
       (define unstimmed-frac
         (if (> active-bio-total 0)
             (fl/ (exact->inexact active-bio-unstimmed) (exact->inexact active-bio-total))
             0.0))
       (when (and (pair? eligible-rev)
                  (or squad-cadence-ok?
                      (fl>= unstimmed-frac STIMPACK-UNSTIMMED-BYPASS-FRAC)))
         ;; SC2 expands mixed Stim to both abilities on the entire selection,
         ;; charging each unit twice. Spend the first batch on the larger group.
         (define-values (marines marauders)
           (partition (lambda (u) (eq? (uh-sym u) 'marine)) (reverse eligible-rev)))
         (for ([group (in-list (sort (list marines marauders) > #:key length))]
               #:break (zero? rem-batches)
               #:when (pair? group))
           ;; Distinct IDs keep the command scheduler from reuniting them.
           (define ability (if (eq? group marines) 'stim-marine 'stim-marauder))
           (define tags (map uh-tag group))
           (when (emit-batch!
                  (tactical-command-batch sid 'viewport-type-click #t
                                          'batch-ability-no-target ability
                                          tags 0 #f #f #f))
             (hash-set! mode-last-ht (cons sid 'stim-last-frame) frame)
             (for ([t (in-list tags)] #:when (hash-has-key? acted-tags t))
               (hash-set! stim-ht t (+ frame STIMPACK-DURATION-FRAMES)))))))
     (define (mode-dwell-ready? uid)
       (>= (- frame (hash-ref mode-last-ht uid -9999)) SIEGE-MODE-DWELL-MIN-FRAMES))
     (define (reenter-siege-ready? uid)
       (and (>= (- frame (hash-ref mode-last-ht uid -9999)) SIEGE-REENTER-DWELL-MIN-FRAMES)
            (>= (- frame (hash-ref mode-last-ht (cons uid 'offscreen-unroot-try) -9999))
                SIEGE-REENTER-DWELL-MIN-FRAMES)))
     (define (mark-mode-toggled! tags)
       (for ([uid (in-list tags)])
         (hash-set! mode-last-ht uid frame)))
     (define (clamp-b-vp-pt x y)
       (define hw (flmax 5.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-w budget)) 1.5)))
       (define hh (flmax 4.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-h budget)) 1.5)))
       (values (flmax (fl- cam-x hw) (flmin (fl+ cam-x hw) x))
               (flmax (fl- cam-y hh) (flmin (fl+ cam-y hh) y))))

     ;; B. Per-Unit Nearest-Enemy Siege Tank / Lurker / Roach Burrow Mode & Fractional Leapfrog
     (when (> rem-batches 0)
       (define rem-siege-pts-ht
         (hash-ref! mode-last-ht 'remembered-enemy-siege-pts make-hash))
       (let ([eg-all (frame-perception-enemy-all-grid fp)]
             [ag-all (frame-perception-ally-all-grid fp)]
             [fresh-siege-bkeys (make-hash)])
         (define ev-all (spatial-grid-entries eg-all))
         (for ([i (in-range (spatial-grid-count eg-all))])
           (define ee (vector-ref ev-all i))
           (when (or (fp-entry-bldg? ee)
                     (memq (fp-entry-sym ee)
                           '(siege-tank siege-tank-sieged lurker-burrowed lurker-mp-burrowed)))
             (define bkey (cons (exact-round (fl/ (fp-entry-x ee) 2.0)) ; physics: 2.0t spatial bucket for remembered enemy siege/structures
                                (exact-round (fl/ (fp-entry-y ee) 2.0))))
             (hash-set! rem-siege-pts-ht bkey (cons (fp-entry-x ee) (fp-entry-y ee)))
             (hash-set! fresh-siege-bkeys bkey #t)))
         (for ([bkey (in-list (hash-keys rem-siege-pts-ht))])
           (unless (hash-has-key? fresh-siege-bkeys bkey)
             (define pt (hash-ref rem-siege-pts-ht bkey #f))
             (when (and (pair? pt)
                        (fp-grid-ormap-within ag-all (car pt) (cdr pt) 8.5 (lambda (_ae _d2) #t)) ; physics: <=8.5t clear allied vision prunes cleared memory
                        (not (fp-grid-ormap-within eg-all (car pt) (cdr pt) 2.5 (lambda (_ee _d2) #t)))) ; physics: 2.5t cleared bucket tolerance
               (hash-remove! rem-siege-pts-ht bkey)))))
       (define all-known-enemy-pts
         (append (for/fold ([acc '()]) ([p (in-list known-enemy-pts)])
                   (if (and (pair? p) (real? (car p)) (real? (cdr p)))
                       (cons (cons (to-fl (car p) map-enemy-x) (to-fl (cdr p) map-enemy-y)) acc)
                       acc))
                 (hash-values rem-siege-pts-ht)))
       (define seen-squad-tanks (make-hasheqv))
       (define all-squad-tanks
         (reverse
          (for/fold ([acc '()])
                    ([u (in-list (append (filter values (map (lambda (t) (fp-ally-unit-by-tag fp t))
                                                             (squad-view-unit-tags squad-view)))
                                         onscreen-units))])
            (define tid (if (hash? u) (uh-tag u) 0))
            (if (and (> tid 0)
                     (not (hash-has-key? seen-squad-tanks tid))
                     (not (hash-has-key? support-set tid))
                     (memq (uh-sym u) '(siege-tank siege-tank-sieged)))
                (begin (hash-set! seen-squad-tanks tid #t) (cons u acc))
                acc))))
       (define multi-tank-line? (>= (length all-squad-tanks) 2))
       (define tank-lf-active?
         (and multi-tank-line?
              (memq sstate '(stage commit))
              (not (eq? sid 'home-defense))))
       (define eff-push-xy
         (let ([cand (if (and (pair? push-target-xy) (real? (car push-target-xy)) (real? (cdr push-target-xy)))
                         (cons (to-fl (car push-target-xy) map-enemy-x) (to-fl (cdr push-target-xy) map-enemy-y))
                         (and (memq sstate '(stage commit))
                              (not (eq? sid 'home-defense))
                              (cons map-enemy-x map-enemy-y)))])
           (and cand
                (memq sstate '(stage commit))
                (not (eq? sid 'home-defense))
                (fl> (dist2d (car cand) (cdr cand) map-home-x map-home-y) 32.0) ; physics: > 32.0t excludes home/Natural rally objectives
                cand)))
       (define (nearest-tank-hold-dist-to ux uy)
         (define d0 (nearest-enemy-dist-to ux uy))
         (define d1
           (for/fold ([md d0]) ([pt (in-list all-known-enemy-pts)])
             (flmin md (dist2d ux uy (car pt) (cdr pt)))))
         (if (and multi-tank-line? eff-push-xy)
             (flmin d1 (dist2d ux uy (car eff-push-xy) (cdr eff-push-xy)))
             d1))
       (define (point-has-spotter-or-scan-sight? px py)
         (or (for/or ([eff (in-list effects)] #:when (hash? eff))
               (and (memq (or (hash-ref eff 'type #f) (hash-ref eff 'sym 'unknown)) '(scanner-sweep))
                    (fl<= (dist2d px py (to-fl (hash-ref eff 'x px) px) (to-fl (hash-ref eff 'y py) py)) 12.5))) ; physics: 13.0t Scanner Sweep reveal radius
             (fp-grid-ormap-within
              ally-all-g px py 11.0 ; physics: 11.0t air spotter high-ground vision radius
              (lambda (ae _d2) (and (not (fp-entry-bldg? ae)) (fp-entry-air? ae)))
              #:include-bldgs? #f)))
       ;; W53-P1-4: Pre-partition ground, live/spotted ground, enemy siege, and enemy combat coordinates
       ;; around all-squad-tanks bbox once into flat flvectors (eliminates 60+ per-Tank grid queries/tick).
       (define-values (tk-live-gnd-x tk-live-gnd-y tk-live-gnd-n
                       tk-siege-live-x tk-siege-live-y tk-siege-live-n
                       tk-combat-x tk-combat-y tk-combat-n)
         (if (null? all-squad-tanks)
             (values (make-flvector 0 0.0) (make-flvector 0 0.0) 0
                     (make-flvector 0 0.0) (make-flvector 0 0.0) 0
                     (make-flvector 0 0.0) (make-flvector 0 0.0) 0)
             (let ()
               (define mnx 1e9) (define mxx -1e9) (define mny 1e9) (define mxy -1e9)
               (for ([u (in-list all-squad-tanks)])
                 (define-values (ux uy) (uh-xy u cam-x cam-y))
                 (when (fl< ux mnx) (set! mnx ux)) (when (fl> ux mxx) (set! mxx ux))
                 (when (fl< uy mny) (set! mny uy)) (when (fl> uy mxy) (set! mxy uy)))
               (define bx0 (fl- mnx 28.0)) (define bx1 (fl+ mxx 28.0)) ; physics: 28.0t leapfrog scan horizon
               (define by0 (fl- mny 28.0)) (define by1 (fl+ mxy 28.0))
               (define eg-tk0 (frame-perception-enemy-all-grid fp))
               (define ev-tk0 (spatial-grid-entries eg-tk0))
               (define en-tk0 (spatial-grid-count eg-tk0))
               (define lgx '()) (define lgy '())
               (define slx '()) (define sly '())
               (define cmx '()) (define cmy '())
               (for ([i (in-range en-tk0)])
                 (define ee (vector-ref ev-tk0 i))
                 (define ex (fp-entry-x ee)) (define ey (fp-entry-y ee))
                 (when (and (fl>= ex bx0) (fl<= ex bx1) (fl>= ey by0) (fl<= ey by1))
                   (when (and (not (fp-entry-bldg? ee)) (fp-entry-combat? ee))
                     (set! cmx (cons ex cmx)) (set! cmy (cons ey cmy)))
                   (when (and (not (fp-entry-air? ee))
                              (or (enemy-hash-live-visible? (fp-entry-unit ee))
                                  (point-has-spotter-or-scan-sight? ex ey)))
                     (set! lgx (cons ex lgx)) (set! lgy (cons ey lgy))
                     (when (memq (fp-entry-sym ee) '(siege-tank siege-tank-sieged lurker-burrowed lurker-mp-burrowed))
                       (set! slx (cons ex slx)) (set! sly (cons ey sly))))))
               (define (mk-pair xs ys)
                 (define n (length xs))
                 (define xfv (make-flvector n 0.0))
                 (define yfv (make-flvector n 0.0))
                 (for ([i (in-range n)] [x (in-list xs)] [y (in-list ys)])
                   (flvector-set! xfv i x) (flvector-set! yfv i y))
                 (values xfv yfv n))
               (define-values (lgxf lgyf lgn) (mk-pair lgx lgy))
               (define-values (slxf slyf sln) (mk-pair slx sly))
               (define-values (cmxf cmyf cmn) (mk-pair cmx cmy))
               (values lgxf lgyf lgn slxf slyf sln cmxf cmyf cmn))))
       (define (flvec-any-within? xfv yfv n ux uy rad rad2)
         (for/or ([i (in-range n)])
           (define dx (fl- ux (flvector-ref xfv i)))
           (and (fl<= (flabs dx) rad)
                (let ([dy (fl- uy (flvector-ref yfv i))])
                  (and (fl<= (flabs dy) rad)
                       (fl<= (fl+ (fl* dx dx) (fl* dy dy)) rad2))))))
       (define (nearest-live-or-spotted-ground-enemy-dist-to ux uy)
         (if (= tk-live-gnd-n 0)
             999.0
             (let ()
               (define md 28.0001)
               (define md2 784.0056) ; physics: 28.0^2 leapfrog scan horizon
               (for ([i (in-range tk-live-gnd-n)])
                 (define dx (fl- ux (flvector-ref tk-live-gnd-x i)))
                 (when (fl< (flabs dx) md)
                   (define dy (fl- uy (flvector-ref tk-live-gnd-y i)))
                   (when (fl< (flabs dy) md)
                     (define d2 (fl+ (fl* dx dx) (fl* dy dy)))
                     (when (fl< d2 md2)
                       (set! md2 d2)
                       (set! md (flsqrt d2))))))
               (if (fl<= md 28.0) md 999.0))))
       (for ([u (in-list all-squad-tanks)] #:when (eq? (uh-sym u) 'siege-tank-sieged))
         (define tid (uh-tag u))
         (define-values (ux uy) (uh-xy u cam-x cam-y))
         (define prev-bf (hash-ref mode-last-ht (cons tid 'tank-blind-nofire-since) #f))
         (when (and prev-bf (< frame prev-bf))
           (hash-remove! mode-last-ht (cons tid 'tank-blind-nofire-since)))
         (if (or (fl<= (nearest-live-or-spotted-ground-enemy-dist-to ux uy) 13.0) ; physics: 13.0t live/spotted weapon sight
                 (fl> (uh-weapon-cd-frames u) 0.05)) ; physics: >0.05f active cannon cooldown confirms live shot
             (hash-remove! mode-last-ht (cons tid 'tank-blind-nofire-since))
             (hash-ref! mode-last-ht (cons tid 'tank-blind-nofire-since) (lambda () frame))))
       (define (tank-blind-nofire-frames u)
         (define tid (uh-tag u))
         (define obs-idle
           (let ([v (hash-ref u 'sieged-idle-frames 0)]) (if (exact-integer? v) v 0)))
         (max obs-idle (max 0 (- frame (hash-ref mode-last-ht (cons tid 'tank-blind-nofire-since) frame)))))
       (define (tank-in-weapon-range? u)
         (let-values ([(ux uy) (uh-xy u cam-x cam-y)])
           (or (fl<= (nearest-live-or-spotted-ground-enemy-dist-to ux uy) 13.0) ; physics: 13.0t Siege Tank weapon range
               (and (< (tank-blind-nofire-frames u) 160) ; pro-data: 160f blind low-ground siege hold before unsiege
                    (fl<= (nearest-ground-enemy-dist-to ux uy) 13.0)))))
       (for ([u (in-list all-squad-tanks)] #:when (eq? (uh-sym u) 'siege-tank-sieged))
         (define tid (uh-tag u))
         (if (tank-in-weapon-range? u)
             (hash-remove! mode-last-ht (cons tid 'tank-oor-since))
             (hash-ref! mode-last-ht (cons tid 'tank-oor-since) (lambda () frame))))
       (define (tank-oor-frames u)
         (define tid (uh-tag u))
         (define obs-idle
           (max (let ([v (hash-ref u 'sieged-idle-frames 0)]) (if (exact-integer? v) v 0))
                (let ([v (hash-ref u 'out-of-range-frames 0)]) (if (exact-integer? v) v 0))))
         (max obs-idle (max 0 (- frame (hash-ref mode-last-ht (cons tid 'tank-oor-since) frame)))))
       (define gnd-es-t
         (filter (lambda (ee) (not (fp-entry-air? ee)))
                 (fp-grid-query-radius (frame-perception-enemy-all-grid fp) scx scy 28.0))) ; physics: 28.0t covers 26.5t leapfrog band
       (define lf-tgt-e
         (and (pair? gnd-es-t)
              (argmin (lambda (ee) (dist2d scx scy (fp-entry-x ee) (fp-entry-y ee))) gnd-es-t)))
       (define near-known-pt
         (and (not lf-tgt-e)
              (pair? all-known-enemy-pts)
              (argmin (lambda (pt) (dist2d scx scy (car pt) (cdr pt))) all-known-enemy-pts)))
       (define lfx
         (cond [lf-tgt-e (fp-entry-x lf-tgt-e)]
               [near-known-pt (car near-known-pt)]
               [eff-push-xy (car eff-push-xy)]
               [else map-enemy-x]))
       (define lfy
         (cond [lf-tgt-e (fp-entry-y lf-tgt-e)]
               [near-known-pt (cdr near-known-pt)]
               [eff-push-xy (cdr eff-push-xy)]
               [else map-enemy-y]))
       (define enemy-siege-or-standoff-130?
         (or (not lf-tgt-e)
             (for/or ([ee (in-list gnd-es-t)])
               (memq (fp-entry-sym ee)
                     '(siege-tank siege-tank-sieged planetary-fortress colossus
                       lurker-burrowed lurker-mp-burrowed thor thor-ap)))
             (for/and ([u (in-list all-squad-tanks)])
               (let-values ([(ux uy) (uh-xy u scx scy)])
                 (fl>= (dist2d ux uy lfx lfy) 13.0))))) ; physics: 13.0t standoff at enemy Siege Tank weapon range
       (define any-live-or-spotted-gnd-e?
         (for/or ([ee (in-list gnd-es-t)])
           (or (enemy-hash-live-visible? (fp-entry-unit ee))
               (point-has-spotter-or-scan-sight? (fp-entry-x ee) (fp-entry-y ee)))))
       (define any-blind-locked-tank?
         (and (not any-live-or-spotted-gnd-e?)
              (for/or ([u (in-list all-squad-tanks)])
                (and (eq? (uh-sym u) 'siege-tank-sieged)
                     (>= (tank-blind-nofire-frames u) 160))))) ; pro-data: >=160f blind low-ground lock suppresses standoff pullback
       (define (eff-siege-engage-max-r ux uy)
         ;; W50-P1-4: Proactively pre-siege at 16.5t vs enemy Siege Tanks / Lurkers (before entering 13.0t fire)
         ;; and at 15.5t vs closing enemy combat units or >=6.0 supply enemy ground combat armies!
         (define-values (has-enemy-siege? closing-v? gnd-army-sup)
           (for/fold ([hs? #f] [cv? #f] [gsup 0.0])
                     ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) ux uy SIEGE-PRE-SIEGE-LINE-RANGE))]
                      #:when (and (not (fp-entry-air? ee))
                                  (not (fp-entry-bldg? ee))
                                  (fp-entry-combat? ee)
                                  (or (enemy-hash-live-visible? (fp-entry-unit ee))
                                      (point-has-spotter-or-scan-sight? (fp-entry-x ee) (fp-entry-y ee)))))
             (define esym (fp-entry-sym ee))
             (define is-siege? (memq esym '(siege-tank siege-tank-sieged lurker-burrowed lurker-mp-burrowed)))
             (define eu (fp-entry-unit ee))
             (define vx (if (hash? eu) (to-fl (hash-ref eu 'vx 0.0) 0.0) 0.0))
             (define vy (if (hash? eu) (to-fl (hash-ref eu 'vy 0.0) 0.0) 0.0))
             (define spd2 (fl+ (fl* vx vx) (fl* vy vy)))
             (define spd (if (fl> spd2 0.04) (flsqrt spd2) 0.0))
             (define proj
               (if (fl> spd 0.0)
                   (let* ([dx (fl- ux (fp-entry-x ee))]
                          [dy (fl- uy (fp-entry-y ee))]
                          [d (flmax 0.01 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
                     (fl+ (fl* vx (fl/ dx d)) (fl* vy (fl/ dy d))))
                   0.0))
             (define closing-u? (and (fl> spd 0.0) (fl> proj (fl* 0.15 spd)))) ; physics: d_dist/dt < 0 closing velocity
             (define d-e (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)))
             (values (or hs? is-siege?)
                     (or cv? (and (fl<= d-e SIEGE-ENGAGE-MAX-RANGE) closing-u?))
                     (if (fl<= d-e SIEGE-ENGAGE-MAX-RANGE) (fl+ gsup (flmax 0.5 (fp-entry-sup ee))) gsup))))
         (cond
           [has-enemy-siege? SIEGE-PRE-SIEGE-LINE-RANGE] ; physics: 16.5t pre-siege line before entering enemy 13.0t Tank/Lurker range
           [(or closing-v? (fl>= gnd-army-sup 6.0)) SIEGE-ENGAGE-MAX-RANGE] ; pro-data: closing enemy or >=6.0 supply ground combat army pre-sieges at 15.5t
           [else SIEGE-ENGAGE-STATIC-MAX-RANGE]))
       (define (tank-holding-siege-line? u)
         ;; W50-P1-4: Hold pre-sieged Tanks steady inside <=16.5t enemy Tank/Lurker line, or during 'stage
         ;; while enemy combat is <=22.0t / <403f post-contact dwell, preventing TvT morph churn!
         (define tid (uh-tag u))
         (define-values (ux uy) (uh-xy u cam-x cam-y))
         (define lcf (hash-ref mode-last-ht (cons tid 'tank-last-contact-f) -9999))
         (define recent-c18?
           (and (>= lcf 0) (>= frame lcf) (< (- frame lcf) SIEGE-CONTACT-HOLD-DWELL-FRAMES)))
         (define enemy-tank-in-line?
           (flvec-any-within? tk-siege-live-x tk-siege-live-y tk-siege-live-n
                              ux uy SIEGE-PRE-SIEGE-LINE-RANGE
                              (fl* SIEGE-PRE-SIEGE-LINE-RANGE SIEGE-PRE-SIEGE-LINE-RANGE)))
         (define enemy-combat-in-22?
           (flvec-any-within? tk-combat-x tk-combat-y tk-combat-n ux uy 22.0 484.0)) ; physics: 22.0t SiegeTank dwell hold envelope
         (or enemy-tank-in-line?
             (and (eq? sstate 'stage) (or enemy-combat-in-22? recent-c18?))))
       (define (tank-in-resige-envelope? u)
         (let-values ([(ux uy) (uh-xy u cam-x cam-y)])
           (if (eq? (uh-sym u) 'siege-tank)
               (fl<= (nearest-live-or-spotted-ground-enemy-dist-to ux uy) (eff-siege-engage-max-r ux uy)) ; physics: 16.5t Tank-line / 15.5t army / 13.2t static re-siege
               (or (fl<= (nearest-live-or-spotted-ground-enemy-dist-to ux uy) 13.0) ; physics: 13.0t live/spotted weapon range
                   (tank-holding-siege-line? u)
                   (and (< (tank-blind-nofire-frames u) 160) ; pro-data: <160f pre-timeout fog-snapshot hold
                        (fl<= (nearest-ground-enemy-dist-to ux uy) 13.0))))))
       (define stage-enemy-combat-22?
         (and (eq? sstate 'stage)
              (fp-grid-ormap-within (frame-perception-enemy-all-grid fp) scx scy 22.0 ; physics: 22.0t staging Tank-line contact horizon
                                    (lambda (ee _d2) (and (not (fp-entry-bldg? ee)) (fp-entry-combat? ee)))
                                    #:include-bldgs? #f)))
       (define tank-lf-plan
         (if (and (>= (length all-squad-tanks) 2)
                  (memq sstate '(stage commit))
                  (not stage-enemy-combat-22?)
                  (or (not (eq? sid 'home-defense))
                      (and enemy-siege-or-standoff-130?
                           (fl> (dist2d scx scy lfx lfy) 14.5))) ; physics: allow outer-base home-defense Tanks >14.5t from enemy Sieged Tanks to leapfrog
                  (or any-live-or-spotted-gnd-e?
                      (and (not any-blind-locked-tank?)
                           (or (not lf-tgt-e)
                               (fl> (dist2d scx scy lfx lfy) 14.5))))) ; physics: >14.5t cross-map approach leapfrog ok, suppress <=14.5t blind cliff pullback
             (plan-fractional-siege-leapfrog
              all-squad-tanks lfx lfy frame
              #:sieged-pred (lambda (u) (eq? (uh-sym u) 'siege-tank-sieged))
              #:in-range-pred tank-in-resige-envelope?
              #:oor-frames-fn tank-oor-frames
              #:min-oor-frames SIEGE-LEAPFROG-OOR-MIN-FRAMES
              #:min-standoff-dist (if enemy-siege-or-standoff-130? 13.0 10.2) ; physics: 13.0t TvT standoff at enemy Tank range
              #:max-leapfrog-dist 26.5 ; physics: 26.5t fractional leapfrog approach envelope
              #:cadence-frames SIEGE-LEAPFROG-OOR-MIN-FRAMES
              #:defending-home? (and (eq? sid 'home-defense)
                                     (not (and enemy-siege-or-standoff-130?
                                               (fl> (dist2d scx scy lfx lfy) 14.5))))
              #:state-ht (squad-ability-state-leapfrog-ht st))
             (hasheqv)))
       (define (tank-has-splash-safe-siege-target? ux uy [max-r SIEGE-ENGAGE-STATIC-MAX-RANGE])
         (define ag-tk (frame-perception-ally-ground-grid fp))
         (define eg-tk (frame-perception-enemy-ground-grid fp))
         (for/or ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) ux uy max-r))] ; physics: 15.5t closing / 13.2t static Tank engage envelope
                  #:when (and (not (fp-entry-air? ee))
                              (or (enemy-hash-live-visible? (fp-entry-unit ee))
                                  (point-has-spotter-or-scan-sight? (fp-entry-x ee) (fp-entry-y ee)))))
           (define ex0 (fp-entry-x ee))
           (define ey0 (fp-entry-y ee))
           (define d0 (dist2d ux uy ex0 ey0))
           (and (fl>= d0 2.0) ; physics: 2.0t minimum Siege Tank firing radius
                (fl<= d0 max-r) ; physics: mobile Siege Tank engage envelope
                (let-values ([(f-cnt f-bio-cnt f-sup)
                              (for/fold ([fc 0] [fbc 0] [fs 0.0])
                                        ([ae (in-list (fp-grid-query-radius ag-tk ex0 ey0 1.65 #:include-bldgs? #f))]) ; physics: 1.65t Tank blast radius
                                (define as (fp-entry-sym ae))
                                (values (+ fc 1)
                                        (if (memq as '(marine marauder ghost reaper scv)) (+ fbc 1) fbc)
                                        (fl+ fs (fp-entry-sup ae))))])
                  (define e-sup
                    (for/fold ([es 0.0])
                              ([oe (in-list (fp-grid-query-radius eg-tk ex0 ey0 1.65 #:include-bldgs? #t))]) ; physics: 1.65t Tank blast radius
                      (fl+ es (if (fp-entry-bldg? oe) 3.0 (fp-entry-sup oe))))) ; pro-data: 3.0 supply equivalent for ground structures
                  (not (or (>= f-cnt 2) ; physics: >=2 friendly ground units inside 1.65t blast radius
                           (and (fl> f-sup 0.0) (not (fl< f-sup (fl* 0.45 e-sup)))) ; governor-param: <0.45x friendly/enemy supply splash gate
                           (and (memq (fp-entry-sym ee) '(zealot zergling baneling ultralisk dark-templar broodling probe drone scv))
                                (>= f-bio-cnt 1)))))))) ; physics: never siege onto melee enemy hugging friendly Bio
       (define siege-up-tags
         (if (eq? sstate 'retreat)
             '()
             (for/list ([u (in-list onscreen-units)]
                        #:when (let ([t (uh-tag u)]
                                     [lf-act (hash-ref tank-lf-plan (uh-tag u) #f)])
                                 (and (not (hash-has-key? support-set t))
                                      (not (hash-has-key? acted-tags t))
                                      (eq? (uh-sym u) 'siege-tank)
                                      (not (and (pair? lf-act) (eq? (car lf-act) 'step-forward)))
                                      (reenter-siege-ready? t)
                                      (let-values ([(ux uy) (uh-xy u cam-x cam-y)])
                                        (define nd (nearest-live-or-spotted-ground-enemy-dist-to ux uy))
                                        (define smax (eff-siege-engage-max-r ux uy))
                                        (and (fl>= nd SIEGE-ENGAGE-MIN-RANGE)
                                             (fl<= nd smax)
                                             (tank-has-splash-safe-siege-target? ux uy smax))))))
               (uh-tag u))))
       (when (pair? siege-up-tags)
         (when (emit-batch!
                (tactical-command-batch sid 'viewport-type-click #t
                                        'batch-ability-no-target 'siege-mode
                                        siege-up-tags 0 #f #f #f))
           (for ([tid (in-list siege-up-tags)])
             (request-siege! mode-last-ht tid frame #f))))
       (when (> rem-batches 0)
         (sync-remembered-enemy-combat-pts! mode-last-ht fp frame)
         (define (tank-non-emerg-unsiege-ok? tid ux uy)
           ;; W52-P0-3: Strict 403f (18s) minimum siege dwell before ANY non-emergency unsiege
           ;; whenever any enemy combat unit (visible OR OWM-remembered within 15s) is <=22.0t!
           (and (or (not (enemy-combat-within-22t-or-mem15? mode-last-ht fp frame ux uy
                                                            known-enemy-pts owm-enemy-staleness-sec))
                    (tank-siege-403f-dwell-ok? mode-last-ht #f tid frame))
                ;; Let the local screen scout past the edge of cannon range
                ;; before packing up a gun with no recent firing history.
                (or (eq? sstate 'retreat)
                    (>= (tank-blind-nofire-frames (fp-ally-unit-by-tag fp tid))
                        SIEGE-LEAPFROG-OOR-MIN-FRAMES)
                    (not (fp-grid-ormap-within
                          ally-all-g ux uy 4.0 ; physics: 13t siege range less 9t Marine sight
                          (lambda (ae _d2) (memq (fp-entry-sym ae) '(marine marauder))))))))
         (define total-sq-tanks (length all-squad-tanks))
         (define sieged-sq-tanks
           (for/fold ([c 0]) ([tu (in-list all-squad-tanks)])
             (if (eq? (uh-sym tu) 'siege-tank-sieged) (+ c 1) c)))
         (define cover-slots-60 (tank-staggered-cover-slots total-sq-tanks sieged-sq-tanks))
         (define forward-screen-ok?
           (or (eq? sstate 'retreat)
               (tank-line-forward-unsiege-screen-ok? fp all-squad-tanks lfx lfy cam-x cam-y)))
         (define sieged-tanks
           (for/list ([u (in-list onscreen-units)]
                      #:when (and (not (hash-has-key? support-set (uh-tag u)))
                                  (not (hash-has-key? acted-tags (uh-tag u)))
                                  (eq? (uh-sym u) 'siege-tank-sieged)))
             u))
         (for ([u (in-list sieged-tanks)])
           (define tid (uh-tag u))
           (define-values (ux uy) (uh-xy u cam-x cam-y))
           (when (or (fl> (uh-weapon-cd-frames u) 0.05) ; physics: >0.05f active cannon cd records combat contact
                     (flvec-any-within? tk-combat-x tk-combat-y tk-combat-n ux uy
                                        SIEGE-THREAT-HOLD-RADIUS-TILES
                                        (fl* SIEGE-THREAT-HOLD-RADIUS-TILES SIEGE-THREAT-HOLD-RADIUS-TILES)))
             (hash-set! mode-last-ht (cons tid 'tank-last-contact-f) frame)))
         (define (tank-has-enemy-threat-24t? u)
           (define lcf (hash-ref mode-last-ht (cons (uh-tag u) 'tank-last-contact-f) -9999))
           (or (and (>= lcf 0) (>= frame lcf) (<= (- frame lcf) 448)) ; pro-data: 448f (20s) recent fog-contact overwatch retention
               (let-values ([(ux uy) (uh-xy u cam-x cam-y)])
                 (or (enemy-combat-within-22t-or-mem15? mode-last-ht fp frame ux uy
                                                        known-enemy-pts owm-enemy-staleness-sec)
                     (fp-grid-ormap-within
                      (frame-perception-enemy-all-grid fp) ux uy 28.0 ; physics: 28.0t enemy siege/threat overwatch horizon (covers full 26.5t leapfrog envelope)
                      (lambda (ee _d2)
                        (or (memq (fp-entry-sym ee)
                                  '(siege-tank siege-tank-sieged planetary-fortress bunker photon-cannon
                                    spine-crawler lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                                    colossus immortal thor thor-ap liberator-ag disruptor))
                            (and (not (fp-entry-air? ee)) (fp-entry-combat? ee))))
                      #:include-bldgs? #t)))))
         (define any-tank-enemy-threat-24t?
           (for/or ([u (in-list sieged-tanks)]) (tank-has-enemy-threat-24t? u)))
         (define fallback-empty-view? (null? (squad-view-unit-tags squad-view)))
         (define (owned-by-this-squad? tid)
           (not (and fallback-empty-view?
                     owner-lookup
                     (let ([ow (owner-lookup tid)])
                       (and ow (not (eq? ow sid)))))))
         (define main-commit-push?
           (or (and (not (eq? sid 'home-defense))
                    (or (and (eq? sid 'main-army) (eq? sstate 'commit))
                        (and main-squad-view (eq? (squad-view-state main-squad-view) 'commit))))
               (and (eq? sid 'home-defense)
                    (eq? sstate 'commit)
                    enemy-siege-or-standoff-130?
                    (fl> (dist2d scx scy lfx lfy) 14.5)))) ; physics: outer-base home-defense Tanks >14.5t from enemy Siege line use fractional commit leapfrog
         (define far-unsiege-thresh (if multi-tank-line? 26.5 22.0)) ; physics: 26.5t multi-Tank leapfrog vs 22.0t solo clear unsiege
         (define base-far-idle-unsiege
           (for/list ([u (in-list sieged-tanks)]
                      #:when (let ([tid (uh-tag u)])
                               (and (owned-by-this-squad? tid)
                                    (let-values ([(ux uy) (uh-xy u cam-x cam-y)])
                                      (define lcf (hash-ref mode-last-ht (cons tid 'tank-last-contact-f) -9999))
                                      (define recent-c18?
                                        (and (>= lcf 0) (>= frame lcf)
                                             (< (- frame lcf) SIEGE-CONTACT-HOLD-DWELL-FRAMES)))
                                      (define melee-ov?
                                        (and (fp-grid-ormap-within (frame-perception-enemy-all-grid fp) ux uy 2.2 ; physics: <2.2t minimum-range blind spot prefilter
                                                                   (lambda (ee _d2)
                                                                     (and (not (fp-entry-air? ee)) (not (fp-entry-bldg? ee)) (fp-entry-combat? ee)))
                                                                   #:include-bldgs? #f)
                                             (let ([local-allies-tk
                                                    (map fp-entry-unit (fp-grid-query-radius ally-all-g ux uy 14.5))]
                                                   [local-enemies-tk
                                                    (map fp-entry-unit (fp-grid-query-radius (frame-perception-enemy-all-grid fp) ux uy 13.5))])
                                               (not (not (evaluate-siege-tank-emergency-unsiege
                                                          u local-allies-tk local-enemies-tk
                                                          #:tracker (squad-ability-state-mode-tracker st)
                                                          #:current-frame frame
                                                          #:max-overrun-range 2.2
                                                          #:require-retreat-vector? #t
                                                          #:home-x map-home-x
                                                          #:home-y map-home-y))))))
                                      (or melee-ov?
                                          (and forward-screen-ok?
                                               (tank-non-emerg-unsiege-ok? tid ux uy)
                                               (or (and (mode-dwell-ready? tid)
                                                        (or (eq? sstate 'retreat) (not recent-c18?))
                                                        (fl> (nearest-tank-hold-dist-to ux uy) far-unsiege-thresh))
                                                   (and (not (tank-holding-siege-line? u))
                                                        (>= (- frame (hash-ref mode-last-ht tid -9999)) 160) ; pro-data: 160f blind uphill siege timeout
                                                        (>= (tank-blind-nofire-frames u) 160)
                                                        (fl> (nearest-live-or-spotted-ground-enemy-dist-to ux uy)
                                                             (if multi-tank-line? 18.0 SIEGE-PRE-SIEGE-LINE-RANGE)) ; physics: live visible 13..18t Tank duel uses fractional leapfrog cap
                                                        (fl<= (nearest-ground-enemy-dist-to ux uy)
                                                              (if multi-tank-line? 14.5 18.0)))))))))) ; physics: <=14.5t blind fog-snapshot cliff lock
             (uh-tag u)))
         ;; W43-P0-2 & W52-P0-3: Close 14.5..26.5t SiegeTankSieged commit dead-zone (>=160f clear, >=403f if enemy <=22t).
         (define commit-oor-160-tanks
           (if (not main-commit-push?)
               '()
               (for/list ([u (in-list sieged-tanks)]
                          #:when (let ([tid (uh-tag u)])
                                   (and (owned-by-this-squad? tid)
                                        (not (memv tid base-far-idle-unsiege))
                                        (not (tank-holding-siege-line? u))
                                        (>= (- frame (hash-ref mode-last-ht tid -9999)) 160) ; pro-data: >=160f no-fire dwell
                                        (>= (max (tank-blind-nofire-frames u) (tank-oor-frames u)) 160)
                                        (let-values ([(ux uy) (uh-xy u cam-x cam-y)])
                                          (and (tank-non-emerg-unsiege-ok? tid ux uy)
                                               (fl> (nearest-live-or-spotted-ground-enemy-dist-to ux uy) 13.2)))))) ; physics: >13.2t weapon range
                 u)))
         (define enemy-threat-in-24t?
           (and (pair? commit-oor-160-tanks)
                (for/or ([u (in-list commit-oor-160-tanks)]) (tank-has-enemy-threat-24t? u))))
         (define (sort-tank-tags-rearmost tags)
           (sort tags >
                 #:key (lambda (tid)
                         (define tu (fp-ally-unit-by-tag fp tid))
                         (if tu (let-values ([(ux uy) (uh-xy tu cam-x cam-y)]) (dist2d ux uy lfx lfy)) 0.0))))
         (define commit-deadzone-unsiege
           (cond
             [(null? commit-oor-160-tanks) '()]
             [(and enemy-threat-in-24t? (not forward-screen-ok?)) '()] ; W62-P0-3B: refuse unsupported forward Tank unsiege
             [(or (not enemy-threat-in-24t?) (<= total-sq-tanks 1))
              (map uh-tag commit-oor-160-tanks)]
             [(<= cover-slots-60 0) '()] ; W62-P0-3B: keep >=60% of Tank line sieged (<=40% simultaneous unsieges)
             [(< (- frame (hash-ref mode-last-ht 'commit-oor-leapfrog-last-f -9999)) 96) '()] ; physics: 96f leapfrog wave cadence lets wave-1 Tanks re-siege before wave-2 unsieges
             [else
              (define rear-sorted
                (sort commit-oor-160-tanks >
                      #:key (lambda (tu) (let-values ([(ux uy) (uh-xy tu cam-x cam-y)]) (dist2d ux uy lfx lfy)))))
              (map uh-tag (take rear-sorted (min cover-slots-60 (length rear-sorted))))]))
         (define raw-far-idle-unsiege (append base-far-idle-unsiege commit-deadzone-unsiege))
         (define far-idle-unsiege
           (if (and (not (eq? sstate 'retreat))
                    (or enemy-threat-in-24t? (and any-tank-enemy-threat-24t? (pair? base-far-idle-unsiege)))
                    (>= total-sq-tanks 2)
                    (> (length raw-far-idle-unsiege) cover-slots-60))
               (take (sort-tank-tags-rearmost raw-far-idle-unsiege) cover-slots-60)
               raw-far-idle-unsiege))
         (define far-unsiege-sel
           (cond
             [(= (length far-idle-unsiege) (length sieged-tanks)) 'viewport-type-click]
             [(= (length far-idle-unsiege) 1) 'single-caster]
             [else 'viewport-box]))
         (cond
           [(pair? far-idle-unsiege)
            (when (emit-batch!
                   (tactical-command-batch sid far-unsiege-sel #t
                                           'batch-ability-no-target 'unsiege
                                           far-idle-unsiege 0 #f #f #f))
              (for ([tid (in-list far-idle-unsiege)] #:when (hash-has-key? acted-tags tid))
                (request-tank-mode! mode-last-ht tid frame
                                  (if (and enemy-threat-in-24t? (memv tid commit-deadzone-unsiege))
                                      'wave 'clear))))]
           [else
            (define raw-unsiege-tags
              (for/list ([(tid act) (in-hash tank-lf-plan)]
                         #:when (let ([tu (fp-ally-unit-by-tag fp tid)])
                                  (and (eq? act 'unsiege)
                                       (hash-has-key? seen-onscreen tid)
                                       (not (hash-has-key? acted-tags tid))
                                       (or (not tu)
                                           (and (not (tank-holding-siege-line? tu))
                                                (let-values ([(ux uy) (uh-xy tu cam-x cam-y)])
                                                  (tank-non-emerg-unsiege-ok? tid ux uy)))))))
                tid))
            ;; W62-P0-3B: Require >=0.70x live ground screen & >=60% sieged Tank cover (<=40% rearmost unsiege)!
            (define unsiege-tags
              (cond
                [(and any-tank-enemy-threat-24t? (not forward-screen-ok?)) '()]
                [(not multi-tank-line?) raw-unsiege-tags]
                [(<= cover-slots-60 0) '()]
                [else
                 (define rear-raw (sort-tank-tags-rearmost raw-unsiege-tags))
                 (take rear-raw (min cover-slots-60 (length rear-raw)))]))
            (when (and (> rem-batches 0) (pair? unsiege-tags))
              (when (emit-batch!
                     (tactical-command-batch sid (if (= (length unsiege-tags) 1) 'single-caster 'viewport-box) #t
                                             'batch-ability-no-target 'unsiege
                                             unsiege-tags 0 #f #f #f))
                (for ([tid (in-list unsiege-tags)] #:when (hash-has-key? acted-tags tid))
                  (request-tank-mode! mode-last-ht tid frame 'advance))))
            (when (> rem-batches 0)
              (define step-entries
                (for/list ([(tid act) (in-hash tank-lf-plan)]
                           #:when (and (pair? act) (eq? (car act) 'step-forward)
                                       (hash-has-key? seen-onscreen tid)
                                       (not (hash-has-key? acted-tags tid))))
                  (cons tid (cdr act))))
              (when (pair? step-entries)
                (define raw-step-tags (map car step-entries))
                (define fn (exact->inexact (length step-entries)))
                (define avg-lx (fl/ (for/fold ([s 0.0]) ([se (in-list step-entries)]) (fl+ s (cadr se))) fn))
                (define avg-ly (fl/ (for/fold ([s 0.0]) ([se (in-list step-entries)]) (fl+ s (cddr se))) fn))
                (define-values (clx cly) (clamp-b-vp-pt avg-lx avg-ly))
                (define any-live-vis-enemy?
                  (for/or ([ee (in-list local-enemy-entries)])
                    (enemy-hash-live-visible? (fp-entry-unit ee))))
                (define step-tags
                  (if (or (>= (length raw-step-tags) 4) (< (length onscreen-units) 8)) ; pro-data: >=4 cohort when vis>=8
                      raw-step-tags
                      (for/fold ([ts raw-step-tags]) ([u (in-list onscreen-units)])
                        (define ut (uh-tag u))
                        (define usym (uh-sym u))
                        (if (and (< (length ts) 4)
                                 (not (memv ut ts))
                                 (not (hash-has-key? acted-tags ut))
                                 (not (hash-has-key? support-set ut))
                                 (eq? (owner-sid-for ut) sid)
                                 (not (hash-has-key? IMMOBILE-SIEGED-MODE-SYMS usym))
                                 (or (eq? usym 'siege-tank)
                                     (and any-live-vis-enemy?
                                          (let-values ([(ux uy) (uh-xy u clx cly)])
                                            (fl<= (dist2d clx cly lfx lfy) (dist2d ux uy lfx lfy))))) ; physics: never pull non-Tank Bio backward
                                 (let-values ([(ux uy) (uh-xy u clx cly)])
                                   (and (fl<= (dist2d ux uy clx cly) 9.0) ; physics: 9.0t local leapfrog escort radius
                                        (or (fl> (uh-weapon-cd-frames u) 0.15)
                                            (fl> (nearest-enemy-dist-to ux uy) 10.5))))) ; physics: >10.5t out of ground range
                            (append ts (list ut))
                            ts))))
                (when (point-in-budget-viewport? budget clx cly)
                  (emit-batch!
                   (tactical-command-batch sid (if (= (length step-tags) 1) 'single-caster 'viewport-box) #t
                                           'batch-move 'move
                                           step-tags 0 clx cly #f)))))])))

     ;; Liberator (2558/2560) & Widow Mine (2095/2097) single-owner Pass B mode toggle + Lurker burrow
     (when (> rem-batches 0)
       (define wm-lib-pool
         (filter (lambda (u)
                   (and (not (hash-has-key? support-set (uh-tag u)))
                        (not (hash-has-key? acted-tags (uh-tag u)))
                        (memq (uh-sym u) '(widow-mine widow-mine-burrowed liberator liberator-ag))))
                 onscreen-units))
       (when (pair? wm-lib-pool)
         (sync-remembered-enemy-combat-pts! mode-last-ht fp frame)
         (define m-trk (squad-ability-state-mode-tracker st))
         (sync-unit-mode-tracker! m-trk wm-lib-pool enemy-units frame #:perception fp)
         (define wm-allies (append onscreen-units ally-bldgs))
         (define wm-rem-pts
           (collect-remembered-enemy-combat-pts mode-last-ht frame known-enemy-pts owm-enemy-staleness-sec))
         (define wm-dirs
           (plan-widow-mine-modes wm-allies enemy-units
                                  #:tracker m-trk
                                  #:current-frame frame
                                  #:remembered-enemy-pts wm-rem-pts))
         (define has-adv-bal?
           (not (not (for/or ([u (in-list ally-upgrades)])
                       (or (memq u '(advanced-ballistics liberator-ag-range-upgrade))
                           (memv u '(140 151))))))) ; sc2-constant: Advanced Ballistics upgrade IDs
         (define lib-cliff-reach (if has-adv-bal? 12.8 9.8)) ; physics: 7.8t cast + 5.0t zone = 12.8t (>7.75t MissileTurret)
         (define remembered-siege-pts
           (let* ([eg-l (frame-perception-enemy-all-grid fp)]
                  [ev-l (spatial-grid-entries eg-l)])
             (append
              (for/fold ([acc '()]) ([i (in-range (spatial-grid-count eg-l))])
                (define ee (vector-ref ev-l i))
                (if (memq (fp-entry-sym ee) '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed))
                    (cons (cons (fp-entry-x ee) (fp-entry-y ee)) acc)
                    acc))
              (filter (lambda (p) (and (pair? p) (real? (car p)) (real? (cdr p)))) cliff-siege-pts))))
         (define lib-harass-targets
           (if (null? remembered-siege-pts)
               #f
               (let ([ht (make-hasheqv)])
                 (for ([u (in-list wm-lib-pool)] #:when (memq (uh-sym u) '(liberator liberator-ag)))
                   (define ltag (uh-tag u))
                   (define-values (lx ly) (uh-xy u cam-x cam-y))
                   (define-values (best-pt _bd)
                     (for/fold ([bp #f] [bd (fl+ lib-cliff-reach 0.5)]) ([pt (in-list remembered-siege-pts)])
                       (define d0 (dist2d lx ly (to-fl (car pt) lx) (to-fl (cdr pt) ly)))
                       (if (fl<= d0 bd) (values (cons (to-fl (car pt) lx) (to-fl (cdr pt) ly)) d0) (values bp bd))))
                   (when best-pt
                     (hash-set! ht ltag best-pt)))
                 (if (> (hash-count ht) 0) ht #f))))
         (define lib-dirs
           (plan-liberator-modes wm-lib-pool enemy-units
                                 #:tracker m-trk
                                 #:current-frame frame
                                 #:harass-zone-targets lib-harass-targets
                                 #:has-range-upg? has-adv-bal?))
         (define wl-sexps
           (for/list ([d (in-list (append lib-dirs wm-dirs))])
             (define sx (unit-mode-directive->sexp d))
             (if (and (pair? sx) (= (length sx) 5) (eq? (first sx) 'cast-spell))
                 (let-values ([(cx0 cy0) (clamp-b-vp-pt (to-fl (fourth sx) scx) (to-fl (fifth sx) scy))])
                   (list 'cast-spell (second sx) (third sx) cx0 cy0))
                 sx)))
         (attach-unit-mode-sexps! sid scx scy wl-sexps acted-tags emit-batch! (lambda () rem-batches)
                                  #:budget budget
                                  #:ability-state st
                                  #:mode-last-ht mode-last-ht
                                  #:frame frame
                                  #:fp fp
                                  #:enemy-units enemy-units
                                  #:onscreen-units onscreen-units))
       ;; Burrowed Widow Mine (`2099` `widow-mine-attack`) dense-clump & friendly-Bio-safe retargeting
       (when (and (> rem-batches 0) (>= (length enemy-units) 2))
         (define wm-retargets 0)
         (for ([u (in-list onscreen-units)]
               #:when (and (> rem-batches 0)
                           (< wm-retargets 2) ; pro-data: <= 2 Widow Mine retargets per step
                           (eq? (uh-sym u) 'widow-mine-burrowed)))
           (define wid (uh-tag u))
           (when (and (> wid 0)
                      (not (hash-has-key? support-set wid))
                      (not (hash-has-key? acted-tags wid))
                      (fl<= (uh-weapon-cd-frames u) 0.5) ; physics: Sentinel Missile ready (off 29s reload cd)
                      (> (- frame (hash-ref mode-last-ht (cons wid 'widow-mine-attack) -9999)) 16)) ; pro-data: 16f retarget debounce
             (define-values (wx wy) (uh-xy u cam-x cam-y))
             (define in-rng-cnt
               (for/sum ([eu (in-list enemy-units)] #:when (hash? eu))
                 (let-values ([(ex0 ey0) (uh-xy eu wx wy)])
                   (if (fl<= (dist2d wx wy ex0 ey0) 5.25) 1 0)))) ; physics: 5.0t Sentinel Missile range + 0.25t hull buffer
             (when (>= in-rng-cnt 2)
               (define best-wm-tgt
                 (select-widow-mine-cluster-target u enemy-units #:ally-units onscreen-units))
               (define ttag (if (hash? best-wm-tgt) (uh-tag best-wm-tgt) 0))
               (when (and (> ttag 0)
                          (not (= ttag (hash-ref mode-last-ht (cons wid 'widow-mine-tgt) -1))))
                 (define-values (tx0 ty0) (uh-xy best-wm-tgt cam-x cam-y))
                 (when (and (point-in-budget-viewport? budget tx0 ty0)
                            (emit-batch!
                             (tactical-command-batch (owner-sid-for wid) 'single-caster #t
                                                     'cast-unit 'widow-mine-attack
                                                     (list wid) ttag #f #f #f)))
                   (set! wm-retargets (+ wm-retargets 1))
                   (hash-set! mode-last-ht (cons wid 'widow-mine-attack) frame)
                   (hash-set! mode-last-ht (cons wid 'widow-mine-tgt) ttag)))))))
       (when (> rem-batches 0)
         (define idle-lib-ags
           (for/list ([u (in-list onscreen-units)]
                      #:when (and (not (hash-has-key? support-set (uh-tag u)))
                                  (not (hash-has-key? acted-tags (uh-tag u)))
                                  (eq? (uh-sym u) 'liberator-ag)
                                  (mode-dwell-ready? (uh-tag u))
                                  (let-values ([(ux uy) (uh-xy u cam-x cam-y)])
                                    (fl> (nearest-enemy-dist-to ux uy) 16.0)))) ; physics: >16.0t empty Defender Zone unsieges
             (uh-tag u)))
         (when (pair? idle-lib-ags)
           (mark-mode-toggled! idle-lib-ags)
           (emit-batch!
            (tactical-command-batch sid 'viewport-type-click #t
                                    'batch-ability-no-target 'morph-liberator-aa
                                    idle-lib-ags 0 #f #f #f))))
       (when (> rem-batches 0)
         (sync-remembered-enemy-combat-pts! mode-last-ht fp frame)
         (define m-trk-wm (squad-ability-state-mode-tracker st))
         (define wm-allies-idle (append onscreen-units ally-bldgs))
         (define idle-burr-wms
           (for/list ([u (in-list onscreen-units)]
                      #:when (let ([wid (uh-tag u)])
                               (and (not (hash-has-key? support-set wid))
                                    (not (hash-has-key? acted-tags wid))
                                    (eq? (uh-sym u) 'widow-mine-burrowed)
                                    (let-values ([(ux uy) (uh-xy u cam-x cam-y)])
                                      (define reloading? (widow-mine-reloading? u))
                                      (define trk-dwell (unit-mode-tracker-widow-mine-dwell-elapsed m-trk-wm wid frame))
                                      (define last-ht-f (hash-ref mode-last-ht wid -9999))
                                      (define ht-dwell (- frame last-ht-f))
                                      (define reload-dwell (if (>= last-ht-f 0) ht-dwell trk-dwell))
                                      (if reloading?
                                          (or (widow-mine-emergency-survival-unburrow? u fp ux uy enemy-units)
                                              (and (>= reload-dwell 22) ; physics: 22f debounce before post-shot reload unburrow
                                                   (widow-mine-reload-unburrow-safe?
                                                    mode-last-ht fp frame u ux uy enemy-units
                                                    known-enemy-pts owm-enemy-staleness-sec)))
                                          (and (widow-mine-358f-dwell-ok?
                                                mode-last-ht
                                                (squad-ability-state-mode-switch-last-frame-ht st)
                                                wid frame m-trk-wm)
                                               (not (enemy-combat-within-r-or-mem15?
                                                     mode-last-ht fp frame ux uy
                                                     WIDOW-MINE-UNBURROW-CLEAR-RADIUS-TILES
                                                     known-enemy-pts owm-enemy-staleness-sec))
                                               (fl> (nearest-enemy-dist-to ux uy) WIDOW-MINE-UNBURROW-CLEAR-RADIUS-TILES)
                                               (not (widow-mine-holding-defense? ux uy u wm-allies-idle '()))))))))
             (uh-tag u)))
         (when (pair? idle-burr-wms)
           (mark-mode-toggled! idle-burr-wms)
           (emit-batch!
            (tactical-command-batch sid 'viewport-type-click #t
                                    'batch-ability-no-target 'widow-mine-unburrow
                                    idle-burr-wms 0 #f #f #f)))))
     (when (> rem-batches 0)
       (define lurker-seismic? (lurker-seismic-spines-researched? ally-upgrades))
       (define lurker-talons?
         (for/or ([u (in-list ally-upgrades)])
           (or (memq u '(adaptive-talons digging-claws zerg-adaptive-talons))
               (memv u '(147 3709))))) ; physics: LotV Adaptive Talons upgrade IDs
       (define lurker-burrow-max-r
         (cond [lurker-seismic? LURKER-BURROW-UPGRADED-RANGE]
               [lurker-talons? LURKER-BURROW-TALONS-RANGE]
               [else LURKER-BURROW-BASE-RANGE]))
       (define lurker-weapon-r (lurker-weapon-range lurker-seismic?))
       (define (lurker-unit? u)
         (not (not (memq (uh-sym u) '(lurker lurker-mp lurker-burrowed lurker-mp-burrowed)))))
       (define (lurker-in-weapon-range? u)
         (let-values ([(ux uy) (uh-xy u cam-x cam-y)])
           (fl<= (nearest-ground-enemy-dist-to ux uy) lurker-weapon-r)))
       (for ([u (in-list onscreen-units)] #:when (and (lurker-unit? u) (lurker-burrowed-pred? u)))
         (define lid (uh-tag u))
         (if (lurker-in-weapon-range? u)
             (hash-remove! mode-last-ht (cons lid 'lurker-oor-since))
             (hash-ref! mode-last-ht (cons lid 'lurker-oor-since) (lambda () frame))))
       (define (lurker-oor-frames u)
         (define lid (uh-tag u))
         (define obs-idle
           (max (let ([v (hash-ref u 'burrowed-idle-frames 0)]) (if (exact-integer? v) v 0))
                (let ([v (hash-ref u 'out-of-range-frames 0)]) (if (exact-integer? v) v 0))))
         (max obs-idle (max 0 (- frame (hash-ref mode-last-ht (cons lid 'lurker-oor-since) frame)))))
       (define all-squad-lurkers
         (filter (lambda (u) (and (not (hash-has-key? support-set (uh-tag u))) (lurker-unit? u)))
                 onscreen-units))
       (define gnd-es-l (filter (lambda (ee) (not (fp-entry-air? ee))) local-enemy-entries))
       (define lf-tgt-l
         (and (pair? gnd-es-l)
              (argmin (lambda (ee) (dist2d scx scy (fp-entry-x ee) (fp-entry-y ee))) gnd-es-l)))
       (define llfx (if lf-tgt-l (fp-entry-x lf-tgt-l) map-enemy-x))
       (define llfy (if lf-tgt-l (fp-entry-y lf-tgt-l) map-enemy-y))
       (define lurker-lf-ht
         (or (hash-ref mode-last-ht 'lurker-leapfrog-state #f)
             (let ([h (make-hasheq)])
               (hash-set! mode-last-ht 'lurker-leapfrog-state h)
               h)))
       (define lurker-lf-plan
         (if (and (>= (length all-squad-lurkers) 2)
                  (memq sstate '(stage commit))
                  (not (eq? sid 'home-defense)))
             (plan-fractional-siege-leapfrog
              all-squad-lurkers llfx llfy frame
              #:sieged-pred lurker-burrowed-pred?
              #:in-range-pred lurker-in-weapon-range?
              #:oor-frames-fn lurker-oor-frames
              #:min-oor-frames SIEGE-LEAPFROG-OOR-MIN-FRAMES
              #:min-standoff-dist (if lurker-seismic? 8.2 6.4)
              #:step-dist 3.8
              #:min-leapfrog-dist 7.5
              #:cadence-frames SIEGE-LEAPFROG-OOR-MIN-FRAMES
              #:defending-home? (eq? sid 'home-defense)
              #:state-ht lurker-lf-ht)
             (hasheqv)))
       (define unburrowed-lurkers
         (for/list ([u (in-list onscreen-units)]
                    #:when (let ([t (uh-tag u)]
                                 [lf-act (hash-ref lurker-lf-plan (uh-tag u) #f)])
                             (and (not (hash-has-key? support-set t))
                                  (not (hash-has-key? acted-tags t))
                                  (memq (uh-sym u) '(lurker lurker-mp))
                                  (not (lurker-burrowed-pred? u))
                                  (not (and (pair? lf-act) (eq? (car lf-act) 'step-forward)))
                                  (reenter-siege-ready? t)
                                  (let-values ([(ux uy) (uh-xy u cam-x cam-y)])
                                    (fl<= (nearest-ground-enemy-dist-to ux uy) lurker-burrow-max-r)))))
           (uh-tag u)))
       (when (pair? unburrowed-lurkers)
         (when (emit-batch!
                (tactical-command-batch sid 'viewport-type-click #t
                                        'batch-ability-no-target 'lurker-burrow
                                        unburrowed-lurkers 0 #f #f #f))
           (mark-mode-toggled! unburrowed-lurkers)))
       (when (> rem-batches 0)
         (define burrowed-lurkers
           (for/list ([u (in-list onscreen-units)]
                      #:when (and (not (hash-has-key? support-set (uh-tag u)))
                                  (not (hash-has-key? acted-tags (uh-tag u)))
                                  (lurker-unit? u)
                                  (lurker-burrowed-pred? u)))
             u))
         (define idle-burrowed-lurkers
           (for/list ([u (in-list burrowed-lurkers)]
                      #:when (and (mode-dwell-ready? (uh-tag u))
                                  (let-values ([(ux uy) (uh-xy u cam-x cam-y)])
                                    (fl> (nearest-enemy-dist-to ux uy) LURKER-UNBURROW-CLEARANCE))))
             (uh-tag u)))
         (cond
           [(pair? idle-burrowed-lurkers)
            (when (emit-batch!
                   (tactical-command-batch sid 'viewport-type-click #t
                                           'batch-ability-no-target 'lurker-unburrow
                                           idle-burrowed-lurkers 0 #f #f #f))
              (mark-mode-toggled! idle-burrowed-lurkers))]
           [else
            (define lf-unburrow-tags
              (for/list ([(lid act) (in-hash lurker-lf-plan)]
                         #:when (and (eq? act 'unsiege) (not (hash-has-key? acted-tags lid))))
                lid))
            (when (and (> rem-batches 0) (pair? lf-unburrow-tags))
              (when (emit-batch!
                     (tactical-command-batch sid (if (= (length lf-unburrow-tags) 1) 'single-caster 'viewport-box) #t
                                             'batch-ability-no-target 'lurker-unburrow
                                             lf-unburrow-tags 0 #f #f #f))
                (mark-mode-toggled! lf-unburrow-tags)
                (for ([lid (in-list lf-unburrow-tags)])
                  (hash-remove! mode-last-ht (cons lid 'lurker-oor-since)))))
            (when (> rem-batches 0)
              (define l-step-entries
                (for/list ([(lid act) (in-hash lurker-lf-plan)]
                           #:when (and (pair? act) (eq? (car act) 'step-forward)
                                       (not (hash-has-key? acted-tags lid))))
                  (cons lid (cdr act))))
              (when (pair? l-step-entries)
                (define raw-step-tags (map car l-step-entries))
                (define fn (exact->inexact (length l-step-entries)))
                (define avg-lx (fl/ (for/fold ([s 0.0]) ([se (in-list l-step-entries)]) (fl+ s (cadr se))) fn))
                (define avg-ly (fl/ (for/fold ([s 0.0]) ([se (in-list l-step-entries)]) (fl+ s (cddr se))) fn))
                (define-values (clx cly) (clamp-b-vp-pt avg-lx avg-ly))
                (define any-live-vis-enemy?
                  (for/or ([ee (in-list local-enemy-entries)])
                    (enemy-hash-live-visible? (fp-entry-unit ee))))
                (define step-tags
                  (if (or (>= (length raw-step-tags) 4) (< (length onscreen-units) 8)) ; pro-data: >=4 cohort when vis>=8
                      raw-step-tags
                      (for/fold ([ts raw-step-tags]) ([u (in-list onscreen-units)])
                        (define ut (uh-tag u))
                        (define usym (uh-sym u))
                        (if (and (< (length ts) 4)
                                 (not (memv ut ts))
                                 (not (hash-has-key? acted-tags ut))
                                 (not (hash-has-key? support-set ut))
                                 (eq? (owner-sid-for ut) sid)
                                 (not (hash-has-key? IMMOBILE-SIEGED-MODE-SYMS usym))
                                 (or (memq usym '(lurker lurker-mp))
                                     (and any-live-vis-enemy?
                                          (let-values ([(ux uy) (uh-xy u clx cly)])
                                            (fl<= (dist2d clx cly llfx llfy) (dist2d ux uy llfx llfy))))) ; physics: never pull non-Lurker units backward
                                 (let-values ([(ux uy) (uh-xy u clx cly)])
                                   (and (fl<= (dist2d ux uy clx cly) 9.0) ; physics: 9.0t local leapfrog escort radius
                                        (or (fl> (uh-weapon-cd-frames u) 0.15)
                                            (fl> (nearest-enemy-dist-to ux uy) 10.5))))) ; physics: >10.5t out of ground range
                            (append ts (list ut))
                            ts))))
                (when (point-in-budget-viewport? budget clx cly)
                  (emit-batch!
                   (tactical-command-batch sid (if (= (length step-tags) 1) 'single-caster 'viewport-box) #t
                                           'batch-move 'move
                                           step-tags 0 clx cly #f)))))])))

     ;; Zerg Burrow Micro (`execute-roach-tunneling-burrow-micro`, `execute-zerg-reactive-burrow-dodge-micro`,
     ;; & `execute-infestor-burrow-cast-micro`, gated on researched `burrow`/`tunneling-claws` & 0 detectors <=11.0t)
     (when (and (> rem-batches 0)
                (or (memq 'burrow ally-upgrades)
                    (memq 'tunneling-claws ally-upgrades)
                    (for/or ([u (in-list onscreen-units)])
                      (memq (uh-sym u) '(roach-burrowed infestor infestor-burrowed)))))
       (define unacted-zerg-burrow-pool
         (filter (lambda (u)
                   (and (not (hash-has-key? acted-tags (uh-tag u)))
                        (memq (uh-sym u) '(roach roach-burrowed infestor infestor-burrowed))))
                 onscreen-units))
       (when (pair? unacted-zerg-burrow-pool)
         (define has-burrow-upg?
           (not (not (or (memq 'burrow ally-upgrades)
                         (memq 'tunneling-claws ally-upgrades)))))
         (define has-tunneling-upg?
           (not (not (memq 'tunneling-claws ally-upgrades))))
         (define burrow-obs
           (hasheq 'frame frame
                   'base-x map-home-x 'base-y map-home-y
                   'researched-upgrades ally-upgrades
                   'burrow-researched? has-burrow-upg?
                   'tunneling-claws? has-tunneling-upg?
                   'ally-units unacted-zerg-burrow-pool
                   'enemy-units enemy-units
                   'enemy-buildings enemy-bldgs
                   'effects effects))
         (define roach-tunnel-acts
           (if has-burrow-upg? (execute-roach-tunneling-burrow-micro burrow-obs) '()))
         (define roach-dodge-acts
           (if has-burrow-upg?
               (execute-zerg-reactive-burrow-dodge-micro
                burrow-obs #:tracker (squad-ability-burrow-dodge-tracker st))
               '()))
         (define infestor-acts
           (execute-infestor-burrow-cast-micro burrow-obs))
         (define bdown-tags-rev '())
         (define bup-tags-rev '())
         (define claimed-burrow (make-hasheqv))
         (define tunnel-moves-rev '())
         (define inf-casts-rev '())
         ;; Pass 1: Collect high-priority Infestor spells & Roach/Infestor burrow-down / burrow-up toggles
         (for ([act (in-list (append infestor-acts roach-tunnel-acts roach-dodge-acts))])
           (when (pair? act)
             (define head (car act))
             (cond
               [(and (eq? head 'cast-spell) (>= (length act) 4))
                (define uid (second act))
                (when (and (exact-positive-integer? uid)
                           (not (hash-has-key? acted-tags uid))
                           (not (hash-has-key? claimed-burrow uid)))
                  (hash-set! claimed-burrow uid #t)
                  (set! inf-casts-rev (cons act inf-casts-rev)))]
               [(and (eq? head 'burrow-down) (>= (length act) 2))
                (define uid (second act))
                (when (and (exact-positive-integer? uid)
                           (not (hash-has-key? acted-tags uid))
                           (not (hash-has-key? claimed-burrow uid)))
                  (hash-set! claimed-burrow uid #t)
                  (set! bdown-tags-rev (cons uid bdown-tags-rev)))]
               [(and (eq? head 'burrow-up) (>= (length act) 2))
                (define uid (second act))
                (when (and (exact-positive-integer? uid)
                           (not (hash-has-key? acted-tags uid))
                           (not (hash-has-key? claimed-burrow uid)))
                  (hash-set! claimed-burrow uid #t)
                  (set! bup-tags-rev (cons uid bup-tags-rev)))]
               [(and (memq head '(roach-tunnel-move move)) (= (length act) 4))
                (define uid (second act))
                (when (and (exact-positive-integer? uid)
                           (not (hash-has-key? acted-tags uid))
                           (not (hash-has-key? claimed-burrow uid)))
                  (set! tunnel-moves-rev (cons act tunnel-moves-rev)))]
               [else (void)])))
         ;; Emit Infestor Neural Parasite (`249`) / Fungal Growth (`74`) casts first
         (define hw-zb (flmax 5.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-w budget)) 1.5)))
         (define hh-zb (flmax 4.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-h budget)) 1.5)))
         (for ([cact (in-list (reverse inf-casts-rev))] #:when (> rem-batches 0))
           (define uid (second cact))
           (define sp-sym (third cact))
           (define iu (fp-ally-unit-by-tag fp uid))
           (define ibur? (and iu (zerg-unit-burrowed? iu 'infestor-burrowed)))
           (cond
             [(and (eq? sp-sym 'neural-parasite)
                   (= (length cact) 4)
                   (memq 'neural-parasite ally-upgrades))
              (define ctag (fourth cact))
              (define teu (and (exact-positive-integer? ctag) (fp-enemy-unit-by-tag fp ctag)))
              (when (and teu
                         (let-values ([(ex0 ey0) (uh-xy teu cam-x cam-y)])
                           (unit-click-in-view? budget ex0 ey0)))
                (emit-batch!
                 (tactical-command-batch (owner-sid-for uid) 'single-caster #t
                                         'cast-unit 'neural-parasite
                                         (list uid) ctag #f #f #f)))]
             [(and (eq? sp-sym 'fungal-growth) (= (length cact) 5))
              (if ibur?
                  (set! bup-tags-rev (cons uid bup-tags-rev))
                  (let* ([ftx (flmax (fl- cam-x hw-zb) (flmin (fl+ cam-x hw-zb) (to-fl (fourth cact) cam-x)))]
                         [fty (flmax (fl- cam-y hh-zb) (flmin (fl+ cam-y hh-zb) (to-fl (fifth cact) cam-y)))])
                    (when (point-in-budget-viewport? budget ftx fty)
                      (emit-batch!
                       (tactical-command-batch (owner-sid-for uid) 'single-caster #t
                                               'cast-point 'fungal-growth
                                               (list uid) 0 ftx fty #f)))))]
             [else (void)]))
         (define clean-bdown (remove-duplicates (reverse bdown-tags-rev) =))
         (when (and (> rem-batches 0) (pair? clean-bdown))
           (emit-batch!
            (tactical-command-batch sid 'viewport-type-click #t
                                    'batch-ability-no-target 'burrow-down
                                    clean-bdown 0 #f #f #f)))
         (define clean-bup (remove-duplicates (reverse bup-tags-rev) =))
         (when (and (> rem-batches 0) (pair? clean-bup))
           (emit-batch!
            (tactical-command-batch sid 'viewport-type-click #t
                                    'batch-ability-no-target 'burrow-up
                                    clean-bup 0 #f #f #f)))
         ;; Tunneling-Claws burrowed Roach / Infestor stealth reposition moves (coalesced for FP8 cohort safety)
         (when (and (> rem-batches 0) (pair? tunnel-moves-rev))
           (define valid-tmoves
             (filter (lambda (m)
                       (define uid (second m))
                       (and (not (hash-has-key? acted-tags uid))
                            (not (hash-has-key? claimed-burrow uid))))
                     (reverse tunnel-moves-rev)))
           (when (pair? valid-tmoves)
             (define t-tags (remove-duplicates (map second valid-tmoves) =))
             (define all-infestors?
               (for/and ([uid (in-list t-tags)])
                 (define u0 (fp-ally-unit-by-tag fp uid))
                 (and u0 (memq (uh-sym u0) '(infestor infestor-burrowed)))))
             (when (or all-infestors? (< live-combat 4) (>= (length t-tags) 2)) ; pro-data: FP8 non-straggler tunneling cohort
               (define fn-t (exact->inexact (length valid-tmoves)))
               (define avg-tx
                 (flmax (fl- cam-x hw-zb)
                        (flmin (fl+ cam-x hw-zb)
                               (fl/ (for/fold ([s 0.0]) ([m (in-list valid-tmoves)]) (fl+ s (to-fl (third m) scx))) fn-t))))
               (define avg-ty
                 (flmax (fl- cam-y hh-zb)
                        (flmin (fl+ cam-y hh-zb)
                               (fl/ (for/fold ([s 0.0]) ([m (in-list valid-tmoves)]) (fl+ s (to-fl (fourth m) scy))) fn-t))))
               (when (point-in-budget-viewport? budget avg-tx avg-ty)
                 (emit-batch!
                  (tactical-command-batch sid (if (= (length t-tags) 1) 'single-caster 'viewport-box) #t
                                          'batch-move 'move
                                          t-tags 0 avg-tx avg-ty #f))))))))
     (void))

     ;; C. Proactive High Templar Exact 2-Tag Archon Pair Merge (`ability 1766` invariant, grouped by owner squad)
     ;; Merges <= 8.0t friendly High Templars whenever `psi-storm` is unresearched OR both have `< 50.0` energy,
     ;; OR (W58-P1-4A) when `>= 4` HTs are alive and `>= 2` HTs have `< 75.0` energy (keeping `>= 2` HTs for Storm)!
     (when (> rem-batches 0)
       (define has-psi-storm-c?
         (for/or ([up (in-list ally-upgrades)])
           (not (not (memv up '(psi-storm psistorm psi-storm-tech psistorm-tech psionic-storm 1126 52))))))
       (define-values (total-ally-ht-cnt high-en-ht-cnt)
         (for/fold ([tc 0] [hc 0]) ([i (in-range (spatial-grid-count ally-all-g))])
           (define ae (vector-ref ally-all-v i))
           (if (eq? (fp-entry-sym ae) 'high-templar)
               (let ([eu (fp-entry-unit ae)])
                 (values (+ tc 1)
                         (if (and (hash? eu) (fl>= (to-fl (hash-ref eu 'energy 0.0) 0.0) 75.0)) (+ hc 1) hc))) ; physics: >=75.0e Storm-ready HT
               (values tc hc))))
       (define enemy-siege-tanks-c
         (let* ([eg-t (frame-perception-enemy-all-grid fp)]
                [ev-t (spatial-grid-entries eg-t)])
           (for/fold ([tc 0]) ([i (in-range (spatial-grid-count eg-t))])
             (if (memq (fp-entry-sym (vector-ref ev-t i)) '(siege-tank siege-tank-sieged)) (+ tc 1) tc))))
       (define storm-ht-reserve-cnt (if (>= enemy-siege-tanks-c 4) 4 2)) ; pro-data: >=4 Siege Tanks preserves 4 Storm HTs (9t Storm outranges 3t Archon)
       (define excess-ht-4? (>= total-ally-ht-cnt (+ storm-ht-reserve-cnt 2))) ; pro-data: >=4 live HTs (>=6 vs Tank wall) unlocks <75e excess Archon merge
       (define excess-keep-cnt (max 0 (- storm-ht-reserve-cnt high-en-ht-cnt))) ; pro-data: reserve Storm HT floor before Archon merge
       (define archon-enemy-descs-c
         (for/fold ([acc '()]) ([ee (in-list local-enemy-entries)])
           (define eu (fp-entry-unit ee))
           (define esym (fp-entry-sym ee))
           (define dt0 (let ([v (and (hash? eu) (hash-ref eu 'display-type 1))]) (if (exact-integer? v) v 1)))
           (define cl0 (let ([v (and (hash? eu) (hash-ref eu 'cloak 0))]) (if (exact-integer? v) v 0)))
           (if (and (hash? eu)
                    (archon-merge-targetable-enemy-combat?
                     esym
                     (not (not (memq esym '(scv probe drone drone-burrowed mule))))
                     (fp-entry-bldg? ee)
                     dt0
                     cl0))
               (cons (vector (fp-entry-x ee) (fp-entry-y ee) esym) acc)
               acc)))
       (define visible-mutas-c
         (for/sum ([ed (in-list archon-enemy-descs-c)])
           (if (eq? (vector-ref ed 2) 'mutalisk) 1 0)))
       (define ht-by-owner (make-hasheq))
       (define excess-by-owner (make-hasheq))
       (for ([u (in-list onscreen-units)]
             #:when (and (not (hash-has-key? acted-tags (uh-tag u)))
                         (eq? (uh-sym u) 'high-templar)
                         (not (spellcaster-channel-protected? u))))
         (define tid (uh-tag u))
         (define-values (ux uy) (uh-xy u cam-x cam-y))
         (define u-en (to-fl (hash-ref u 'energy 0.0) 0.0))
         (define close-combat-85t?
           (and (< visible-mutas-c 3)
                (fl>= u-en 50.0) ; physics: >= 50.0 energy energized Templar mid-fight cocoon guard
                (for/or ([ee (in-list local-enemy-entries)] #:when (not (fp-entry-bldg? ee)))
                  (fl<= (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)) 8.5)))) ; physics: 8.5t mid-fight cocoon exclusion radius
         (define fb-target-9t?
           (and (< visible-mutas-c 3)
                (fl>= u-en 50.0) ; physics: 50.0 energy Feedback cast requirement
                (for/or ([ee (in-list local-enemy-entries)] #:when (not (fp-entry-bldg? ee)))
                  (and (fl<= (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)) 9.0) ; physics: 9.0t local Feedback window
                       (fl>= (to-fl (hash-ref (fp-entry-unit ee) 'energy 0.0) 0.0) 50.0))))) ; physics: >= 50.0e enemy caster
         (define osid (resolved-batch-owner tid sid))
         (cond
           [(and (not close-combat-85t?)
                 (not fb-target-9t?)
                 (or (>= visible-mutas-c 3) ; pro-data: >= 3 Mutalisks emergency AA-Archon override
                     (not has-psi-storm-c?)
                     (fl< u-en 50.0))) ; physics: < 50.0 energy cannot Storm or Feedback
            (hash-set! ht-by-owner osid (cons (vector tid ux uy u-en) (hash-ref ht-by-owner osid '())))]
           [(and excess-ht-4?
                 has-psi-storm-c?
                 (not fb-target-9t?)
                 (fl< u-en 75.0)) ; physics: < 75.0 energy excess HT merges into Archon
            (hash-set! excess-by-owner osid (cons (vector tid ux uy u-en) (hash-ref excess-by-owner osid '())))]))
       (for ([(osid ex-recs) (in-hash excess-by-owner)])
         (define sorted-ex (sort ex-recs (lambda (a b) (fl< (vector-ref a 3) (vector-ref b 3)))))
         (define take-n (max 0 (- (length sorted-ex) excess-keep-cnt)))
         (when (> take-n 0)
           (hash-set! ht-by-owner osid (append (reverse (take sorted-ex take-n)) (hash-ref ht-by-owner osid '())))))
       (for ([(osid rev-recs) (in-hash ht-by-owner)]
             #:when (and (> rem-batches 0) (>= (length rev-recs) 2))) ; physics: exact 2-Templar Archon pair
         (let loop-pairs ([rem (reverse rev-recs)] [used-p (make-hasheqv)])
           (when (and (> rem-batches 0) (pair? rem) (pair? (cdr rem)))
             (define r1 (car rem))
             (define t1 (vector-ref r1 0))
             (cond
               [(hash-has-key? used-p t1)
                (loop-pairs (cdr rem) used-p)]
               [else
                (define x1 (vector-ref r1 1))
                (define y1 (vector-ref r1 2))
                (define en1 (vector-ref r1 3))
                (define-values (best-r2 _bd)
                  (for/fold ([br #f] [bd 14.001]) ; physics: <= 14.0t prompt EMP'd / spent / excess Templar Archon merge radius
                            ([r2 (in-list (cdr rem))]
                             #:when (not (hash-has-key? used-p (vector-ref r2 0))))
                    (define x2 (vector-ref r2 1))
                    (define y2 (vector-ref r2 2))
                    (define en2 (vector-ref r2 3))
                    (define max-pair-d
                      (if (or (>= visible-mutas-c 3)
                              (and (fl< en1 50.0) (fl< en2 50.0))
                              (and excess-ht-4? (fl< en1 75.0) (fl< en2 75.0)))
                          14.001 8.001)) ; physics: <= 14.0t dry/excess vs <= 8.0t pre-Storm
                    (define d (dist2d x1 y1 x2 y2))
                    (if (and (fl< d max-pair-d)
                             (fl< d bd)
                             (archon-merge-pair-safe? 'high-templar en1 x1 y1
                                                      'high-templar en2 x2 y2
                                                      archon-enemy-descs-c
                                                      #:allow-excess-under-75e? excess-ht-4?
                                                      #:psi-storm-researched? has-psi-storm-c?
                                                      #:allow-combat-merge-when-dry-or-pre-storm? #t))
                        (values r2 d)
                        (values br bd))))
                (cond
                  [best-r2
                   (define t2 (vector-ref best-r2 0))
                   (hash-set! used-p t1 #t)
                   (hash-set! used-p t2 #t)
                   (emit-batch!
                    (tactical-command-batch osid 'viewport-box #t
                                            'batch-ability-no-target 'archon-warp
                                            (list t1 t2) 0 #f #f #f))
                   (loop-pairs (cdr rem) used-p)]
                  [else
                   (loop-pairs (cdr rem) used-p)])])))))

     ;; D. Disruptor Purification Nova & Friendly `disruptor-phased` (733) Steering
     (when (> rem-batches 0)
       (define hw-d (flmax 5.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-w budget)) 1.5)))
       (define hh-d (flmax 4.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-h budget)) 1.5)))
       (define (clamp-d-vp x y)
         (values (flmax (fl- cam-x hw-d) (flmin (fl+ cam-x hw-d) x))
                 (flmax (fl- cam-y hh-d) (flmin (fl+ cam-y hh-d) y))))
       (define extra-live-novas
         (for/fold ([acc '()]) ([i (in-range (spatial-grid-count ally-all-g))])
           (define ae (vector-ref ally-all-v i))
           (define nu (fp-entry-unit ae))
           (define nid (uh-tag nu))
           (define utid (and (hash? nu) (or (hash-ref nu 'unit_type #f) (hash-ref nu 'unit-type 0))))
           (if (and (hash? nu)
                    (> nid 0)
                    (or (eq? (fp-entry-sym ae) 'disruptor-phased) (equal? utid 733))
                    (not (hash-has-key? seen-onscreen nid))
                    (not (hash-has-key? acted-tags nid))
                    (point-in-budget-viewport? budget (fp-entry-x ae) (fp-entry-y ae)))
               (cons nu acc)
               acc)))
       (define dis-step-pool
         (append extra-live-novas
                 (filter (lambda (u) (not (hash-has-key? acted-tags (uh-tag u)))) onscreen-units)))
       (define dis-pool
         (filter (lambda (u) (eq? (uh-sym u) 'disruptor)) dis-step-pool))
       (define ally-novas
         (filter (lambda (u)
                   (or (eq? (uh-sym u) 'disruptor-phased)
                       (equal? (or (hash-ref u 'unit_type #f) (hash-ref u 'unit-type 0)) 733)))
                 dis-step-pool))
       (define enemy-novas
         (filter (lambda (eu)
                   (and (hash? eu)
                        (or (memq (uh-sym eu) '(disruptor disruptor-phased))
                            (memv (or (hash-ref eu 'unit_type #f) (hash-ref eu 'unit-type 0)) '(694 733)))))
                 enemy-units))
       ;; A live ball can still hit miners after the attackers disappear.
       (when (or (pair? ally-novas)
                 (and (pair? enemy-units) (or (pair? dis-pool) (pair? enemy-novas))))
         (define dis-tr (squad-ability-state-disruptor-tracker st))
         (define d-acts
           (step-disruptor-tactical-micro!
            dis-step-pool
            enemy-units
            #:tracker dis-tr
            #:record-casts? #f
            #:perception fp
            #:current-frame frame
            #:home-x map-home-x
            #:home-y map-home-y))
         (define sorted-d-acts
           (sort d-acts
                 (lambda (a b)
                   (define (d-rank x)
                     (cond
                       [(not (pair? x)) 9]
                       [(eq? (car x) 'purification-nova) 1]
                       [(and (eq? (car x) 'move) (>= (length x) 2)
                             (let ([u0 (fp-ally-unit-by-tag fp (second x))])
                               (and u0 (eq? (uh-sym u0) 'disruptor-phased))))
                        0]
                       [else 2]))
                   (< (d-rank a) (d-rank b)))))
         ;; The planner scores the requested point. If the camera clips it,
         ;; check the actual endpoint before issuing either a cast or a move.
         ;; An in-flight Nova can still move out of an occupied mineral line.
         (define (nova-clip-safe? tx ty x y [from-x #f] [from-y #f])
           (or (and (fl= tx x) (fl= ty y))
               (not
                (fp-grid-nearest
                 (frame-perception-ally-ground-grid fp) x y DISRUPTOR-NOVA-FF-CHECK-RADIUS
                 #:pred
                 (lambda (a)
                   (and (or (fp-entry-true-worker? a) (memq (fp-entry-sym a) '(mule drone-burrowed)))
                        (ground-nova-vulnerable-unit? (fp-entry-unit a))
                        (or (not from-x)
                            (fl<= (dist2d x y (fp-entry-x a) (fp-entry-y a))
                                  (dist2d from-x from-y (fp-entry-x a) (fp-entry-y a))))))))))
         (define disruptor-caster-kite-rev '())
         (define anti-nova-scatter-rev '())
         (define nova-blink-rev '())
         (define snipe-by-etag (make-hasheqv))
         (define mode-ht-d (squad-ability-state-mode-last-frame-ht st))
         (define (push-nova-cam-req! nx0 ny0)
           (hash-set! mode-ht-d 'step-camera-requests
                      (list (camera-salience-request 'nova-ball nx0 ny0 0.99 #t 50)))) ; physics: 50f P0 Nova camera lock
         (for ([da (in-list sorted-d-acts)]
               #:when (and (> rem-batches 0) (pair? da) (>= (length da) 3)))
           (define head (car da))
           (define uid (second da))
           (define dsid (owner-sid-for uid))
           (when (and (exact-positive-integer? uid)
                      (not (hash-has-key? acted-tags uid)))
             (cond
               [(and (eq? head 'purification-nova) (>= (length da) 4))
                (define raw-tx (to-fl (third da) scx))
                (define raw-ty (to-fl (fourth da) scy))
                (define-values (ntx nty) (clamp-d-vp raw-tx raw-ty))
                (when (and (point-in-budget-viewport? budget ntx nty)
                           (nova-clip-safe? raw-tx raw-ty ntx nty)
                           (disruptor-nova-stagger-ready? claims frame DISRUPTOR-NOVA-STAGGER-DEFAULT-FRAMES #:commit? #f))
                  (when (emit-batch!
                         (tactical-command-batch dsid 'single-caster #t
                                                 'cast-point 'purification-nova
                                                 (list uid) 0 ntx nty #f))
                    (record-disruptor-cooldown! dis-tr uid frame)
                    (record-disruptor-nova-cast! claims frame)
                    (define cast-v (vector frame ntx nty))
                    (hash-set! mode-ht-d 'last-nova-cast-rec cast-v)
                    (set-squad-ability-state-latest-ally-nova-cast! st cast-v)
                    (push-nova-cam-req! ntx nty)))]
               [(and (memq head '(move split pre-split)) (>= (length da) 4))
                (define raw-tx (to-fl (third da) scx))
                (define raw-ty (to-fl (fourth da) scy))
                (define-values (mtx mty) (clamp-d-vp raw-tx raw-ty))
                (define u0 (fp-ally-unit-by-tag fp uid))
                (define utid0 (and (hash? u0) (or (hash-ref u0 'unit_type #f) (hash-ref u0 'unit-type 0))))
                (cond
                  [(and u0 (or (eq? (uh-sym u0) 'disruptor-phased) (equal? utid0 733)))
                   (define-values (nx0 ny0) (uh-xy u0 mtx mty))
                   (push-nova-cam-req! raw-tx raw-ty)
                   ;; Never emit a viewport-clamped Move that pulls the Nova ball backward away from raw-tx/raw-ty!
                   (when (and (point-in-budget-viewport? budget mtx mty)
                              (nova-clip-safe? raw-tx raw-ty mtx mty nx0 ny0)
                              (or (fl<= (dist2d mtx mty raw-tx raw-ty) 0.35) ; physics: target already inside viewport clamp
                                  (fl< (dist2d mtx mty raw-tx raw-ty)
                                       (fl- (dist2d nx0 ny0 raw-tx raw-ty) 0.25)))) ; physics: clamped point strictly advances >=0.25t toward target
                     (define-values (mx my) (nova-landing-order fp u0 nx0 ny0 mtx mty clamp-d-vp))
                     (when (and mx (point-in-budget-viewport? budget mx my))
                       (emit-batch!
                        (tactical-command-batch 'nova-ball 'single-caster #t
                                                'batch-move 'move
                                                (list uid) 0 mx my #f))))]
                  [(and u0 (point-in-budget-viewport? budget mtx mty)
                        (eq? head 'move) (eq? (uh-sym u0) 'disruptor))
                   (set! disruptor-caster-kite-rev (cons (list uid mtx mty) disruptor-caster-kite-rev))]
                  [(and u0 (point-in-budget-viewport? budget mtx mty))
                   (set! anti-nova-scatter-rev (cons (list uid u0 mtx mty) anti-nova-scatter-rev))])]
               [(and (eq? head 'blink) (>= (length da) 4))
                (define-values (btx bty) (clamp-d-vp (to-fl (third da) scx) (to-fl (fourth da) scy)))
                (when (point-in-budget-viewport? budget btx bty)
                  (set! nova-blink-rev (cons (list uid btx bty) nova-blink-rev)))]
               [(eq? head 'attack-unit)
                (define etag (third da))
                (define eu (and (exact-positive-integer? etag) (fp-enemy-unit-by-tag fp etag)))
                (when (and (exact-positive-integer? etag)
                           (or (not eu)
                               (let-values ([(ex ey) (uh-xy eu cam-x cam-y)])
                                 (point-in-budget-viewport? budget ex ey))))
                  (hash-set! snipe-by-etag etag (cons uid (hash-ref snipe-by-etag etag '()))))]
               [else (void)])))
         ;; 1. Coalesce emergency Stalker Blink dodges into 1 cohort cast-point batch
         (when (and (> rem-batches 0) (pair? nova-blink-rev))
           (define b-es (filter (lambda (e) (not (hash-has-key? acted-tags (first e)))) (reverse nova-blink-rev)))
           (when (pair? b-es)
             (define seed (car b-es))
             (define same-side (filter (lambda (e) (fl<= (dist2d (second seed) (third seed) (second e) (third e)) 6.0)) b-es))
             (define fn-b (exact->inexact (length same-side)))
             (define-values (bx* by*)
               (clamp-d-vp (fl/ (for/fold ([s 0.0]) ([e (in-list same-side)]) (fl+ s (second e))) fn-b)
                           (fl/ (for/fold ([s 0.0]) ([e (in-list same-side)]) (fl+ s (third e))) fn-b)))
             (define b-tags (map first b-es))
             (emit-batch!
              (tactical-command-batch (owner-sid-for (car b-tags))
                                      (if (= (length b-tags) 1) 'single-caster 'squad-cohort) #t
                                      'cast-point 'blink b-tags 0 bx* by* #f))))
         ;; 2. 2-wing lateral anti-Nova scatter (>=4 tags/wing, or single safer lateral wing + padding)
         (define sc-es (filter (lambda (e) (not (hash-has-key? acted-tags (first e)))) (reverse anti-nova-scatter-rev)))
         (emit-anti-nova-2wing-scatter! sc-es enemy-units dis-tr onscreen-units
                                        acted-tags support-set live-combat map-home-x map-home-y
                                        clamp-d-vp budget (lambda () rem-batches) emit-batch! owner-sid-for)
         ;; 3. Coalesce parent-Disruptor fizzle snipes into 1 batch-attack-unit ONLY when (< live-combat 8) or (>= snipes 4)
         (when (and (> rem-batches 0) (> (hash-count snipe-by-etag) 0))
           (define best-pair
             (argmax (lambda (kv) (length (cdr kv))) (hash->list snipe-by-etag)))
           (define etag (car best-pair))
           (define snipe-tags
             (filter (lambda (t) (not (hash-has-key? acted-tags t)))
                     (remove-duplicates (reverse (cdr best-pair)) =)))
           (when (and (pair? snipe-tags)
                      (or (< live-combat 8) (>= (length snipe-tags) 4))) ; pro-data: >=4 attackers when live-combat>=8
             (emit-batch!
              (tactical-command-batch (owner-sid-for (car snipe-tags))
                                      (if (= (length snipe-tags) 1) 'single-caster 'viewport-box) #t
                                      'batch-attack-unit 'attack snipe-tags etag #f #f #f))))
         ;; 4. Pure Disruptor caster retreat (1 clean caster batch-move, never mixed with anti-Nova scatter)
         (when (and (> rem-batches 0) (pair? disruptor-caster-kite-rev))
           (define dc-entries
             (filter (lambda (e) (not (hash-has-key? acted-tags (first e))))
                     (reverse disruptor-caster-kite-rev)))
           (when (pair? dc-entries)
             (define dc-tags (map first dc-entries))
             (define fn-dc (exact->inexact (length dc-entries)))
             (define dcx (fl/ (for/fold ([s 0.0]) ([e (in-list dc-entries)]) (fl+ s (second e))) fn-dc))
             (define dcy (fl/ (for/fold ([s 0.0]) ([e (in-list dc-entries)]) (fl+ s (third e))) fn-dc))
             (emit-batch!
              (tactical-command-batch (owner-sid-for (car dc-tags))
                                      (if (= (length dc-tags) 1) 'single-caster 'viewport-box) #t
                                      'batch-move 'move
                                      dc-tags 0 dcx dcy #f))))))

     ;; E. Pro-Calibrated Spellcasters, Stalker Blink & Combat Unit Abilities
     (when (> rem-batches 0)
       (define mode-ht-sp (squad-ability-state-mode-last-frame-ht st))
       (define (has-upg-any? syms)
         (for/or ([u (in-list ally-upgrades)])
           (not (not (memv u syms)))))
       (define (clamp-vp-pt x y)
         (define hw (flmax 5.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-w budget)) 1.5))) ; physics: 1.5t safe screen margin
         (define hh (flmax 4.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-h budget)) 1.5))) ; physics: 1.5t safe screen margin
         (values (flmax (fl- cam-x hw) (flmin (fl+ cam-x hw) x))
                 (flmax (fl- cam-y hh) (flmin (fl+ cam-y hh) y))))

       ;; E0 (runs after E2 & E1): Swarm Host Locusts, Banshee Cloak, Void Ray Alignment, KD8, Adept Shade, Carrier Interceptors
       (define (run-pass-e0!)
       (when (> rem-batches 0)
       (define vr-align-tags '())
       (define carrier-int-tags '())
       (define banshee-cloak-ok? (has-upg-any? '(banshee-cloak cloaking-field 790 20)))
       (for ([u (in-list onscreen-units)] #:when (> rem-batches 0))
         (define uid (uh-tag u))
         (define usym (uh-sym u))
         (define usid (owner-sid-for uid))
         (when (and (> uid 0) (not (hash-has-key? acted-tags uid)))
           (define-values (ux uy) (uh-xy u cam-x cam-y))
           (define u-buffs (let ([v (hash-ref u 'buffs '())]) (if (list? v) v '())))
           (cond
             ;; Swarm Host Spawn Locusts (2704, 918f = 41s cooldown)
             [(and (memq usym '(swarm-host swarm-host-mp))
                   (> (- frame (hash-ref mode-ht-sp (cons uid 'spawn-locusts) -9999)) 918) ; physics: 41.0s (918f) Swarm Host Locust cooldown
                   (pair? local-enemy-entries))
              (define ne (car local-enemy-entries))
              (define dx (fl- (fp-entry-x ne) ux))
              (define dy (fl- (fp-entry-y ne) uy))
              (define d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
              (define step-d (flmin d 8.0)) ; physics: <=8.0t on-screen directional Locust launch point
              (define-values (lx ly)
                (clamp-vp-pt (fl+ ux (fl* step-d (fl/ dx d)))
                             (fl+ uy (fl* step-d (fl/ dy d)))))
              (hash-set! mode-ht-sp (cons uid 'spawn-locusts) frame)
              (emit-batch!
               (tactical-command-batch usid 'single-caster #t
                                       'cast-point 'spawn-locusts
                                       (list uid) 0 lx ly #f))]
             ;; Banshee Cloak (392, upgrade-gated!)
             [(and (eq? usym 'banshee)
                   banshee-cloak-ok?
                   (fl>= (to-fl (hash-ref u 'energy 0.0) 0.0) 25.0) ; physics: 25.0 energy Banshee Cloak activation
                   (not (memv (hash-ref u 'cloak 0) '(1 2 4)))
                   (not (or (memq 'cloak-banshee u-buffs) (memq 'banshee-cloak u-buffs) (memv 7 u-buffs)))
                   (fl<= (nearest-enemy-dist-to ux uy) 13.0) ; physics: 13.0t anti-air danger cloak trigger
                   (> (- frame (hash-ref mode-ht-sp (cons uid 'cloak-banshee) -9999)) 112)) ; pro-data: 5.0s cloak toggle debounce
              (hash-set! mode-ht-sp (cons uid 'cloak-banshee) frame)
              (emit-batch!
               (tactical-command-batch usid 'single-caster #t
                                       'batch-ability-no-target 'cloak-banshee
                                       (list uid) 0 #f #f #f))]
             ;; Void Ray Prismatic Alignment (2393) vs Armored within 7.5t
             [(and (eq? usym 'void-ray)
                   (not (fp-prismatic-aligned? u))
                   (> (- frame (hash-ref mode-ht-sp (cons uid 'prismatic-alignment) -9999)) 314) ; physics: 14.0s (314f) Prismatic Alignment cycle
                   (for/or ([ee (in-list local-enemy-entries)] #:when (not (fp-entry-bldg? ee)))
                     (and (fl<= (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)) 7.5) ; physics: 6.0t Void Ray beam + 1.5t engage buffer
                          (memq (fp-entry-sym ee)
                                '(battlecruiser corruptor roach marauder stalker immortal siege-tank
                                  siege-tank-sieged thor thor-ap ultralisk viking-fighter liberator
                                  carrier tempest brood-lord colossus warp-prism)))))
              (hash-set! mode-ht-sp (cons uid 'prismatic-alignment) frame)
              (set! vr-align-tags (cons uid vr-align-tags))]
             ;; Reaper KD8 Charge (2588, 314f = 14s cooldown)
             [(and (eq? usym 'reaper)
                   (> (- frame (hash-ref mode-ht-sp (cons uid 'kd8-charge) -9999)) 314)) ; physics: 14.0s (314f) KD8 Charge cooldown
              ;; Local TvT replay 1797351426143212201, loops 85 to 117: two
              ;; charges landed together and expired 32 loops later. Share the
              ;; pending point across casters, including the next micro beat.
              (define spacing 1.5) ; governor-param: group neighboring aim points within 1.5 tiles
              (for/or ([ee (in-list local-enemy-entries)]
                       #:unless (or (fp-entry-bldg? ee) (fp-entry-air? ee)
                                    (fp-entry-hallucination? ee) (eq? (fp-entry-sym ee) 'kd8-charge)))
                (define x (fp-entry-x ee))
                (define y (fp-entry-y ee))
                (define-values (px py) (kd8-intercept fp ee ux uy))
                (define-values (kx ky) (clamp-vp-pt px py))
                (and (point-in-budget-viewport? budget x y)
                     (point-in-budget-viewport? budget px py)
                     (fl<= (dist2d ux uy x y) 5.5) ; physics: 5.0t throw range + 0.5t pursuit lead
                     (not (spell-point-claimed? claims 'kd8-charge kx ky spacing frame))
                     (emit-batch!
                      (tactical-command-batch usid 'single-caster #t
                                              'cast-point 'kd8-charge
                                              (list uid) 0 kx ky #f))
                     (begin
                       (spell-claim-point?! claims 'kd8-charge kx ky spacing frame kd8-delay)
                       (hash-set! mode-ht-sp (cons uid 'kd8-charge) frame)
                       #t)))]
             ;; Carrier Build Interceptors (1042) when minerals >= 15 and not on cooldown
             [(and (eq? usym 'carrier)
                   (>= (frame-perception-minerals fp) 15) ; physics: 15 mineral Interceptor cost
                   (> (- frame (hash-ref mode-ht-sp (cons uid 'build-interceptors) -9999)) 90)) ; pro-data: 90f Interceptor queue check
              (hash-set! mode-ht-sp (cons uid 'build-interceptors) frame)
              (set! carrier-int-tags (cons uid carrier-int-tags))]
             ;; Oracle Pulsar Beam Off (2376) after >=100f idle dwell & Defensive Choke Stasis Ward (2505)
             [(eq? usym 'oracle)
              (define beam-on?
                (or (memq 'oracle-weapon u-buffs) (memq 'pulsar-beam u-buffs)
                    (memv 99 u-buffs) (memv 56 u-buffs)))
              (define near-gnd-e?
                (for/or ([ee (in-list local-enemy-entries)] #:when (not (fp-entry-bldg? ee)))
                  (and (not (fp-entry-air? ee))
                       (fl<= (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)) 9.0)))) ; physics: 4.0t beam + 5.0t pursuit window
              (cond
                [beam-on?
                 (define on-since
                   (hash-ref! mode-ht-sp (cons uid 'oracle-beam-since) (lambda () frame)))
                 (when (and (not near-gnd-e?)
                            (>= (- frame on-since) 100)) ; pro-data: >=100f (~4.5s) idle dwell before shutting Pulsar Beam off
                   (hash-remove! mode-ht-sp (cons uid 'oracle-beam-since))
                   (emit-batch!
                    (tactical-command-batch usid 'single-caster #t
                                            'batch-ability-no-target 'pulsar-beam-off
                                            (list uid) 0 #f #f #f)))]
                [else
                 (hash-remove! mode-ht-sp (cons uid 'oracle-beam-since))
                 (when (and (fl>= (to-fl (hash-ref u 'energy 0.0) 0.0) 100.0) ; physics: 50.0e Stasis Ward + >=50.0e reserve for Revelation/PulsarBeam
                            (fl> (nearest-enemy-dist-to ux uy) 12.0) ; physics: safe peacetime choke trap placement
                            (>= (- frame (hash-ref mode-ht-sp 'oracle-stasis-global-f -9999)) 1008) ; pro-data: >=45s (1008f) global Stasis Ward cooldown
                            (= (spell-unit-claim-count claims 'oracle-stasis-global-cd 1 frame) 0)
                            (for/or ([b (in-list ally-bldgs)] #:when (hash? b))
                              (and (eq? (uh-sym b) 'nexus)
                                   (let-values ([(bx0 by0) (uh-xy b ux uy)])
                                     (fl<= (dist2d ux uy bx0 by0) 14.0))))) ; physics: <=14t natural/third choke guard
                   (define dx (fl- map-enemy-x ux))
                   (define dy (fl- map-enemy-y uy))
                   (define d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
                   (define-values (wx wy)
                     (clamp-vp-pt (fl+ ux (fl* 3.5 (fl/ dx d))) ; physics: 3.5t forward natural ramp trap placement
                                  (fl+ uy (fl* 3.5 (fl/ dy d)))))
                   (define main-breached-18?
                     (for/or ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) map-home-x map-home-y 18.0))]) ; physics: 18.0t Main Nexus breach check
                       (and (not (fp-entry-bldg? ee))
                            (not (memq (fp-entry-sym ee) '(overlord observer overseer larva egg))))))
                   (define region-trap-16?
                     (fp-grid-ormap-within ally-all-g wx wy 16.0 ; pro-data: <=1 live OracleStasisTrap within 16.0t region
                                           (lambda (ae _d2)
                                             (and (memq (fp-entry-sym ae) '(oracle-stasis-trap stasis-ward)) #t))
                                           #:include-bldgs? #t))
                   (when (and (not region-trap-16?)
                              (or main-breached-18?
                                  (fl> (dist2d map-home-x map-home-y wx wy) 18.0))) ; physics: >18.0t clear of own Main Nexus unless Main breached
                     (when (emit-batch!
                            (tactical-command-batch usid 'single-caster #t
                                                    'cast-point 'stasis-ward
                                                    (list uid) 0 wx wy #f))
                       (hash-set! mode-ht-sp (cons uid 'stasis-ward) frame)
                       (hash-set! mode-ht-sp 'oracle-stasis-global-f frame)
                       (spell-claim-unit?! claims 'oracle-stasis-global-cd 1 frame 1008 #:caster-tag uid))))])]
             ;; Phoenix Graviton Beam (173) on high-value ground target when >=1 air-capable ally can shoot it
             [(and (eq? usym 'phoenix)
                   (fl>= (to-fl (hash-ref u 'energy 0.0) 0.0) 50.0) ; physics: 50.0 energy Graviton Beam cost
                   (for/or ([au (in-list onscreen-units)])
                     (and (not (= (uh-tag au) uid))
                          (memq (uh-sym au) '(phoenix stalker void-ray carrier tempest marine hydralisk corruptor)))))
              (define lift-tgt
                (for/or ([ee (in-list local-enemy-entries)]
                         #:when (and (not (fp-entry-bldg? ee)) (not (fp-entry-air? ee))))
                  (define eu (fp-entry-unit ee))
                  (define etag (fp-entry-tag ee))
                  (and (memq (fp-entry-sym ee)
                             '(immortal siege-tank siege-tank-sieged lurker lurker-mp lurker-burrowed
                               lurker-mp-burrowed ravager cyclone high-templar infestor disruptor queen))
                       (not (fp-graviton-beam? eu))
                       (> (- frame (hash-ref mode-ht-sp (cons 'graviton-tgt etag) -9999)) 224) ; physics: 10s lift target dedup
                       (fl<= (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)) 6.0) ; physics: 4.0t Graviton Beam + 2.0t approach
                       (point-in-budget-viewport? budget (fp-entry-x ee) (fp-entry-y ee))
                       etag)))
              (when lift-tgt
                (hash-set! mode-ht-sp (cons 'graviton-tgt lift-tgt) frame)
                (emit-batch!
                 (tactical-command-batch usid 'single-caster #t
                                         'cast-unit 'graviton-beam
                                         (list uid) lift-tgt #f #f #f)))]
             [else (void)])))
       (when (pair? shade-parents)
         (steer-active-adept-shades! live-adept-shades adept-shade-cancelled-this-step? mode-ht-sp sstate
                                     local-enemy-entries map-home-x map-home-y map-enemy-x map-enemy-y
                                     budget clamp-vp-pt acted-tags (lambda () rem-batches) emit-batch!))
       (plan-adept-shade-cast! fp sid sstate onscreen-units live-adept-shades local-enemy-entries
                               mode-ht-sp frame map-home-x map-home-y map-enemy-x map-enemy-y
                               clamp-vp-pt acted-tags (lambda () rem-batches) emit-batch!)
       (when (and (> rem-batches 0) (pair? vr-align-tags))
         (emit-batch!
          (tactical-command-batch sid 'viewport-type-click #t
                                  'batch-ability-no-target 'prismatic-alignment
                                  (reverse vr-align-tags) 0 #f #f #f)))
       (when (and (> rem-batches 0) (pair? carrier-int-tags))
         (emit-batch!
          (tactical-command-batch sid 'viewport-type-click #t
                                  'batch-ability-no-target 'build-interceptors
                                  (reverse carrier-int-tags) 0 #f #f #f)))
       (void)))

       ;; E1 (runs right after E2): Stalker Blink-Back & Batched Cohort Forward-Blink (`plan-stalker-blink-micro`)
       (define (run-pass-e1!)
       (when (> rem-batches 0)
         (define has-stalker?
           (for/or ([u (in-list onscreen-units)])
             (and (eq? (uh-sym u) 'stalker) (not (hash-has-key? acted-tags (uh-tag u))))))
         (when (and has-stalker? (pair? enemy-units))
           (define trial-b-claims (clone-spell-claims claims))
           (define b-dirs
             (plan-stalker-blink-micro
              onscreen-units enemy-units trial-b-claims frame
              #:researched-upgrades ally-upgrades
              #:allow-forward? allow-forward-blink?
              #:exclude-tags (hash-keys acted-tags)))
           (define-values (fwd-cohort-dirs back-single-dirs)
             (partition (lambda (bd)
                          (memq (spell-directive-pattern-name bd)
                                '(stalker-blink-forward-snipe stalker-blink-uphill-in)))
                        b-dirs))
           (when (and (> rem-batches 0) (pair? back-single-dirs))
             (define-values (bd-rev btags-rev bsx bsy bcnt)
               (for/fold ([ds '()] [ts '()] [sx 0.0] [sy 0.0] [n 0]) ([bd (in-list back-single-dirs)])
                 (define cid (spell-directive-caster-tag bd))
                 (if (and (> cid 0) (not (hash-has-key? acted-tags cid)))
                     (values (cons bd ds) (cons cid ts)
                             (fl+ sx (spell-directive-target-x bd))
                             (fl+ sy (spell-directive-target-y bd))
                             (+ n 1))
                     (values ds ts sx sy n))))
             (when (> bcnt 0)
               (define back-tags (reverse btags-rev))
               (define fn-b (exact->inexact bcnt))
               (define-values (bx by) (clamp-vp-pt (fl/ bsx fn-b) (fl/ bsy fn-b)))
               (when (emit-batch!
                      (tactical-command-batch (owner-sid-for (car back-tags))
                                              (if (= (length back-tags) 1) 'single-caster 'squad-cohort) #t
                                              'cast-point 'blink
                                              back-tags 0 bx by #f))
                 (for ([bd (in-list (reverse bd-rev))]
                       #:when (hash-has-key? acted-tags (spell-directive-caster-tag bd)))
                   (commit-admitted-spell-directive! claims trial-b-claims bd frame)))))
           (when (and (> rem-batches 0) (pair? fwd-cohort-dirs))
             (define-values (cd-rev ctags-rev csx csy ccnt)
               (for/fold ([ds '()] [ts '()] [sx 0.0] [sy 0.0] [n 0]) ([bd (in-list fwd-cohort-dirs)])
                 (define cid (spell-directive-caster-tag bd))
                 (if (and (> cid 0) (not (hash-has-key? acted-tags cid)))
                     (values (cons bd ds) (cons cid ts)
                             (fl+ sx (spell-directive-target-x bd))
                             (fl+ sy (spell-directive-target-y bd))
                             (+ n 1))
                     (values ds ts sx sy n))))
             (when (> ccnt 0)
               ;; Only the planner checks Blink cooldown, reach and landing
               ;; vision. Keep the admitted tags and their claims identical.
               (define cohort-tags (reverse ctags-rev))
               (define fn (exact->inexact ccnt))
               (define-values (cbx cby) (clamp-vp-pt (fl/ csx fn) (fl/ csy fn)))
               (when (emit-batch!
                      (tactical-command-batch (owner-sid-for (car cohort-tags)) 'squad-cohort #t
                                              'cast-point 'blink
                                              cohort-tags 0 cbx cby #f))
                 (for ([bd (in-list (reverse cd-rev))]
                       #:when (hash-has-key? acted-tags (spell-directive-caster-tag bd)))
                   (commit-admitted-spell-directive! claims trial-b-claims bd frame)))))))
       (void))

       ;; E2. Pro-Calibrated Spellcasters (Storm, Feedback, EMP, Snipe, Yamato, Tactical Jump, Bile, Fungal, Neural, Abduct, Cloud, Matrix, Transfuse, Consume, Cloak, Oracle, Overseer, Medivac)
       (when (> rem-batches 0)
         (define eff-upgs (if (null? ally-upgrades) '(none) ally-upgrades))
         (define psi-ok? (has-upg-any? '(psi-storm psistorm psi-storm-tech psistorm-tech 1126 52)))
         (define ghost-clk-ok? (has-upg-any? '(personal-cloaking ghost-cloak 820 25)))
         (define neural-ok? (has-upg-any? '(neural-parasite research-neural-parasite neural 1455 101)))
         (define yamato-ok?
           (or (has-upg-any? '(weapon-refit yamato-cannon 1532 76))
               (for/or ([b (in-list ally-bldgs)] #:when (hash? b))
                 (and (eq? (uh-sym b) 'fusion-core)
                      (fl>= (to-fl (hash-ref b 'build-progress 1.0) 1.0) 0.999)))))
         (define shroud-ok?
           (or (has-upg-any? '(microbial-shroud))
               (not neural-ok?)))
         ;; Exclude units whose primary modes/cooldowns are owned by Pass D (Disruptor), E0 (SwarmHost), B (Lurker), or F (Cyclone)
         (define dedicated-excl-tags
           (append (hash-keys acted-tags)
                   (for/fold ([acc '()]) ([u (in-list onscreen-units)])
                     ;; The structure attack planner must not reclaim a
                     ;; committed worker raid, including in the support pass.
                     (if (or (memq (uh-sym u)
                                   '(swarm-host swarm-host-mp disruptor disruptor-phased cyclone
                                     lurker lurker-mp lurker-burrowed lurker-mp-burrowed))
                             (and main-worker-raid? (eq? (uh-sym u) 'dark-templar)
                                  (eq? (owner-sid-for (uh-tag u)) 'main-army)))
                         (cons (uh-tag u) acc)
                         acc))))
         (when (pair? (fp-grid-query-radius (frame-perception-ally-all-grid fp)
                                            map-enemy-x map-enemy-y 14.0)) ; physics: 14.0t live friendly vision of enemy main
           (hash-set! mode-ht-sp 'last-enemy-main-seen-frame frame))
         (define eff-enemy-staleness-sec
           (let ([explicit-st (to-fl owm-enemy-staleness-sec -1.0)])
             (if (fl>= explicit-st 0.0)
                 explicit-st
                 (fl/ (exact->inexact
                       (max 0 (- frame (hash-ref mode-ht-sp 'last-enemy-main-seen-frame -9999))))
                      22.4)))) ; sc2-constant: 22.4 Faster frames per game second
         (define enemy-ranged-known-fp?
           (let* ([eg-r (frame-perception-enemy-all-grid fp)]
                  [ev-r (spatial-grid-entries eg-r)])
             (for/or ([i (in-range (spatial-grid-count eg-r))])
               (define ee (vector-ref ev-r i))
               (and (not (fp-entry-bldg? ee))
                    (not (not (memq (fp-entry-sym ee) PASS-0D-RANGED-THREAT-SYMS)))))))
         (define trial-claims (clone-spell-claims claims))
         (define raw-s-dirs
           (step-pro-spellcaster-micro!
            onscreen-units enemy-units
            #:claims trial-claims
            #:current-frame frame
            #:ally-buildings ally-bldgs
            #:enemy-buildings enemy-bldgs
            #:effects effects
            #:researched-upgrades eff-upgs
            #:psi-storm-researched? psi-ok?
            #:ghost-cloak-researched? ghost-clk-ok?
            #:neural-parasite-researched? neural-ok?
            #:microbial-shroud-ok? shroud-ok?
            #:yamato-researched? yamato-ok?
            #:home-x map-home-x
            #:home-y map-home-y
            #:natural-x map-nat-x
            #:natural-y map-nat-y
            #:enemy-base-x map-enemy-x
            #:enemy-base-y map-enemy-y
            #:inject-queen-tags inject-queen-tags
            #:exclude-tags (append (hash-keys repair-crews) dedicated-excl-tags)
            #:perception fp
            #:owm-tech-entropy owm-tech-entropy
            #:owm-enemy-staleness-sec eff-enemy-staleness-sec
            #:enemy-ranged-known? enemy-ranged-known-fp?))
         (define-values (rep-dirs combat-s-dirs)
           (partition (lambda (sd) (eq? (spell-directive-ability sd) 'repair)) raw-s-dirs))
         (set! deferred-repair-dirs rep-dirs)
         (set! deferred-repair-trial trial-claims)
         (define (spell-dir-priority-rank sd)
           (define tm (spell-directive-target-mode sd))
           (define ab0 (spell-directive-ability sd))
           (cond
             [(memq ab0 '(guardian-shield corrosive-bile emp-round psi-storm
                          blinding-cloud abduct interference-matrix
                          purification-nova fungal-growth))
              -1] ; governor-param: pre-contact first-volley spells & GS/Bile win opening batch slots
             [(memq tm '(move kite)) 2]
             [(and (fl<= min-enemy-dist 13.5) ; physics: <=13.5t pre-contact/active contact prioritizes direct combat spells
                   (memq ab0 '(spawn-changeling hallucination-oracle hallucination-phoenix)))
              1]
             [else 0]))
         (define s-dirs
           (sort combat-s-dirs
                 (lambda (a b) (< (spell-dir-priority-rank a) (spell-dir-priority-rank b)))))
         (define ready-bile-dir-cnt
           (for/sum ([sd (in-list s-dirs)])
             (if (eq? (spell-directive-ability sd) 'corrosive-bile) 1 0)))
         (when (and (>= ready-bile-dir-cnt 2) (>= max-batches 1)) ; pro-data: lift rapid Ravager Bile volley slots for >=2 ready Ravagers
           (define bile-slot-cap (min ready-bile-dir-cnt (max 3 (+ max-batches 2)))) ; pro-data: multi-volley Bile burst cap
           (when (< rem-batches bile-slot-cap)
             (set! rem-batches bile-slot-cap)))
         (define caster-leash-rev '())
         (define caster-atk-by-ttag (make-hasheqv))
         (define caustic-spray-by-ttag (make-hasheqv))
         (for ([sd (in-list s-dirs)]
               #:when (> rem-batches 0))
           (define cid (spell-directive-caster-tag sd))
           (define csid (owner-sid-for cid))
           (define raw-ab (spell-directive-ability sd))
           (define ab
             (case raw-ab
               [(psionic-transfer adept-shade) 'adept-phase-shift]
               [(ignite-afterburners) 'medivac-boost]
               [(revelation) 'oracle-revelation]
               [(archon morph-archon) 'archon-warp]
               [else raw-ab]))
           (define tmode (spell-directive-target-mode sd))
           (define pat-name (spell-directive-pattern-name sd))
           (define suppress-oracle-route?
             (and (eq? pat-name 'oracle-route-proactive-stasis-ward)
                  (or (memq csid '(harass-prong-a harass-prong-b))
                      (not (memq sstate '(stage regroup)))
                      (<= (- frame (hash-ref mode-ht-sp (cons cid 'oracle-proactive-route) -9999)) 224)))) ; pro-data: 10.0s (224f) route debounce prevents solo-osc
           (when (and (> cid 0)
                      (not suppress-oracle-route?)
                      (not (hash-has-key? acted-tags cid)))
             (define admitted?
               (case tmode
                 [(none)
                  (emit-batch!
                   (tactical-command-batch csid 'single-caster #t
                                           'batch-ability-no-target ab
                                           (list cid) 0 #f #f #f))]
                 [(hold-position)
                  (emit-batch!
                   (tactical-command-batch csid 'single-caster #t
                                           'batch-hold 'hold-position
                                           (list cid) 0 #f #f #f))]
                 [(point move kite)
                  (define raw-px (to-fl (spell-directive-target-x sd) cam-x))
                  (define raw-py (to-fl (spell-directive-target-y sd) cam-y))
                  (define edge-aoe-r
                    (if (eq? tmode 'point)
                        (case ab
                          [(emp-round emp) (to-fl (sc2-spell-effect-radius 'emp-round 1.5) 1.5)]
                          [(psi-storm psistorm) (to-fl (sc2-spell-effect-radius 'psi-storm 1.5) 1.5)]
                          [(blinding-cloud) (to-fl (sc2-spell-effect-radius 'blinding-cloud 2.0) 2.0)]
                          [(fungal-growth) (to-fl (sc2-spell-effect-radius 'fungal-growth 2.25) 2.25)]
                          [(corrosive-bile) (flmax 1.0 (to-fl (sc2-spell-effect-radius 'corrosive-bile 1.0) 1.0))]
                          [(force-field forcefield) (to-fl (sc2-spell-effect-radius 'force-field 1.7) 1.7)]
                          [else 0.0])
                        0.0))
                  (define-values (ptx pty)
                    (cond
                      [(point-in-budget-viewport? budget raw-px raw-py)
                       (values raw-px raw-py)]
                      [(eq? tmode 'kite)
                       (define-values (ux uy) (uh-xy (fp-ally-unit-by-tag fp cid) cam-x cam-y))
                       (viewport-escape-point budget ux uy raw-px raw-py)]
                      [(or (eq? ab 'tactical-jump) (eq? tmode 'move))
                       (let* ([dx (fl- raw-px cam-x)]
                              [dy (fl- raw-py cam-y)]
                              [d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
                         (clamp-vp-pt (fl+ cam-x (fl* 8.5 (fl/ dx d))) ; physics: 8.5t in-viewport jump/escape vector
                                      (fl+ cam-y (fl* 8.5 (fl/ dy d)))))]
                      [(fl> edge-aoe-r 0.0)
                       (define vp-hw (fl* 0.5 (fairplay-tactical-budget-viewport-w budget)))
                       (define vp-hh (fl* 0.5 (fairplay-tactical-budget-viewport-h budget)))
                       (define nbx (flmax (fl- cam-x vp-hw) (flmin (fl+ cam-x vp-hw) raw-px)))
                       (define nby (flmax (fl- cam-y vp-hh) (flmin (fl+ cam-y vp-hh) raw-py)))
                       (define out-d (dist2d raw-px raw-py nbx nby))
                       (define max-out (flmin 1.2 (fl* 0.8 edge-aoe-r))) ; physics: <= min(1.2t, 0.8 * aoe_r) edge AoE clip margin
                       (if (fl<= out-d max-out)
                           (let ([ihw (flmax 1.0 (fl- vp-hw 0.25))] ; physics: 0.25t inner margin guarantees 0 off-screen violations
                                 [ihh (flmax 1.0 (fl- vp-hh 0.25))])
                             (values (flmax (fl- cam-x ihw) (flmin (fl+ cam-x ihw) raw-px))
                                     (flmax (fl- cam-y ihh) (flmin (fl+ cam-y ihh) raw-py))))
                           (values raw-px raw-py))]
                      [else
                       (values raw-px raw-py)]))
                  (and (point-in-budget-viewport? budget ptx pty)
                       (not (and (eq? ab 'corrosive-bile)
                                 (or (not (fl= ptx raw-px)) (not (fl= pty raw-py)))
                                 (or (bile-worker-at-risk? ptx pty fp onscreen-units)
                                     (bile-approach-at-risk? ptx pty fp onscreen-units))))
                       (if (memq tmode '(move kite))
                           (begin
                             (set! caster-leash-rev (cons (list sd cid ptx pty) caster-leash-rev))
                             #f)
                           (emit-batch!
                            (tactical-command-batch csid 'single-caster #t
                                                    'cast-point ab
                                                    (list cid) 0 ptx pty #f))))]
                 [(unit attack-unit)
                  (define ttag (spell-directive-target-tag sd))
                  (define te-u (or (fp-enemy-unit-by-tag fp ttag)
                                   (fp-ally-unit-by-tag fp ttag)))
                  (define target-onscreen?
                    (or (not te-u)
                        (let-values ([(tx0 ty0) (uh-xy te-u cam-x cam-y)])
                          (point-in-budget-viewport? budget tx0 ty0))))
                  (cond
                    [(and (> ttag 0) target-onscreen?)
                     (cond
                       [(or (eq? tmode 'attack-unit) (eq? ab 'attack-unit))
                        (hash-set! caster-atk-by-ttag ttag
                                   (cons (cons sd cid) (hash-ref caster-atk-by-ttag ttag '())))
                        #f]
                       [(eq? ab 'caustic-spray)
                        (hash-set! caustic-spray-by-ttag ttag
                                   (cons (cons sd cid) (hash-ref caustic-spray-by-ttag ttag '())))
                        #f]
                       [else
                        (let ([ok? (emit-batch!
                                    (tactical-command-batch csid 'single-caster #t
                                                            'cast-unit ab
                                                            (list cid) ttag #f #f #f))])
                          (when (and ok? (or (eq? ab 'snipe) (eq? ab 'steady-targeting)))
                            (lock-ghost-snipe-channel! claims cid frame))
                          ok?)])]
                    [(and (eq? ab 'viper-consume) te-u (not target-onscreen?))
                     (define cu-v (fp-ally-unit-by-tag fp cid))
                     (define-values (vx0 vy0) (if cu-v (uh-xy cu-v cam-x cam-y) (values cam-x cam-y)))
                     (define-values (alt-bldg _alt-sc)
                       (for/fold ([bb #f] [bs -1.0e9])
                                 ([bh (in-list ally-bldgs)] #:when (hash? bh))
                         (define btag (uh-tag bh))
                         (define bsc0 (zerg-healthy-consume-bldg-score bh))
                         (cond
                           [(or (<= btag 0) (fl<= bsc0 0.0)) (values bb bs)]
                           [else
                            (define-values (bx0 by0) (uh-xy bh cam-x cam-y))
                            (define bd (dist2d vx0 vy0 bx0 by0))
                            (define ccnt (spell-unit-claim-count trial-claims 'viper-consume btag frame))
                            (define bcap (zerg-healthy-consume-bldg-max-casters bh))
                            (if (and (point-in-budget-viewport? budget bx0 by0)
                                     (fl<= bd 36.0) ; physics: 36.0t Consume structure reach
                                     (< ccnt bcap)
                                     (not (fp-active-enemy-combat-within? fp bx0 by0 10.0))) ; physics: 10.0t safe Consume radius
                                (let ([sc (fl- bsc0 (fl+ (fl* 2.0 bd) (fl* 35.0 (exact->inexact ccnt))))])
                                  (if (fl> sc bs) (values bh sc) (values bb bs)))
                                (values bb bs))])))
                     (if alt-bldg
                         (let* ([alt-tag (uh-tag alt-bldg)]
                                [alt-cap (zerg-healthy-consume-bldg-max-casters alt-bldg)]
                                [_claimed (spell-claim-unit?! trial-claims 'viper-consume alt-tag frame 45
                                                              #:caster-tag cid #:max-casters alt-cap)])
                           (emit-batch!
                            (tactical-command-batch csid 'single-caster #t
                                                    'cast-unit 'viper-consume
                                                    (list cid) alt-tag #f #f #f)))
                         (let-values ([(tx0 ty0) (uh-xy te-u cam-x cam-y)])
                           (define qtx (quantize-minimap tx0))
                           (define qty (quantize-minimap ty0))
                           (emit-batch!
                            (tactical-command-batch csid 'control-group #f
                                                    'batch-move 'move
                                                    (list cid) 0 qtx qty #f))
                           #f))]
                    [else #f])]
                 [(pair)
                  (define ttag (spell-directive-target-tag sd))
                  (define is-archon-merge? (eq? ab 'archon-warp))
                  (define archon-tank-reserve-ok?
                    (if (not is-archon-merge?)
                        #t
                        (let* ([abt-e2 (frame-perception-ally-by-tag fp)]
                               [cu0 (and (hash? abt-e2) (hash-ref abt-e2 cid #f))]
                               [tu0 (and (hash? abt-e2) (hash-ref abt-e2 ttag #f))]
                               [cen0 (if (hash? cu0) (to-fl (hash-ref cu0 'energy 0.0) 0.0) 0.0)] ; physics: 0.0e fallback
                               [ten0 (if (hash? tu0) (to-fl (hash-ref tu0 'energy 0.0) 0.0) 0.0)] ; physics: 0.0e fallback
                               [cx0 (if (hash? cu0) (to-fl (hash-ref cu0 'x cam-x) cam-x) cam-x)]
                               [cy0 (if (hash? cu0) (to-fl (hash-ref cu0 'y cam-y) cam-y) cam-y)]
                               [tx0 (if (hash? tu0) (to-fl (hash-ref tu0 'x cam-x) cam-x) cam-x)]
                               [ty0 (if (hash? tu0) (to-fl (hash-ref tu0 'y cam-y) cam-y) cam-y)]
                               [enemy-descs-e2
                                (for/fold ([acc '()]) ([ee (in-list local-enemy-entries)])
                                  (define eu (fp-entry-unit ee))
                                  (define esym (fp-entry-sym ee))
                                  (define dt0 (let ([v (and (hash? eu) (hash-ref eu 'display-type 1))]) (if (exact-integer? v) v 1)))
                                  (define cl0 (let ([v (and (hash? eu) (hash-ref eu 'cloak 0))]) (if (exact-integer? v) v 0)))
                                  (if (and (hash? eu)
                                           (archon-merge-targetable-enemy-combat?
                                            esym
                                            (not (not (memq esym '(scv probe drone drone-burrowed mule))))
                                            (fp-entry-bldg? ee)
                                            dt0
                                            cl0))
                                      (cons (vector (fp-entry-x ee) (fp-entry-y ee) esym) acc)
                                      acc))]
                               [muta-cnt-e2
                                (for/sum ([ed (in-list enemy-descs-e2)])
                                  (if (eq? (vector-ref ed 2) 'mutalisk) 1 0))]
                               [excess-ok-e2?
                                (let* ([tot-ht-e2
                                        (for/fold ([tc 0]) ([i (in-range (spatial-grid-count ally-all-g))])
                                          (if (eq? (fp-entry-sym (vector-ref ally-all-v i)) 'high-templar) (+ tc 1) tc))]
                                       [eg-t2 (frame-perception-enemy-all-grid fp)]
                                       [ev-t2 (spatial-grid-entries eg-t2)]
                                       [tot-tanks-e2
                                        (for/fold ([tc 0]) ([i (in-range (spatial-grid-count eg-t2))])
                                          (if (memq (fp-entry-sym (vector-ref ev-t2 i)) '(siege-tank siege-tank-sieged)) (+ tc 1) tc))]
                                       [res-ht-e2 (if (>= tot-tanks-e2 4) 4 2)]) ; pro-data: >=4 map Siege Tanks reserves 4 Storm HTs
                                  (>= tot-ht-e2 (+ res-ht-e2 2)))]) ; pro-data: >=6 HTs vs Tank wall (or >=4 HTs otherwise) unlocks <75e merge
                          (and (or (not psi-ok?)
                                   (>= muta-cnt-e2 3)
                                   (and (fl< cen0 50.0) (fl< ten0 50.0)) ; physics: <50.0e dry Templars always eligible
                                   excess-ok-e2?)
                               (archon-merge-pair-safe? 'high-templar cen0 cx0 cy0
                                                        'high-templar ten0 tx0 ty0
                                                        enemy-descs-e2
                                                        #:allow-excess-under-75e? excess-ok-e2?
                                                        #:psi-storm-researched? psi-ok?
                                                        #:allow-combat-merge-when-dry-or-pre-storm? #t)))))
                  (and (> ttag 0)
                       (not (= cid ttag))
                       (not (hash-has-key? acted-tags ttag))
                       (eq? (owner-sid-for ttag) csid)
                       archon-tank-reserve-ok?
                       (emit-batch!
                        (tactical-command-batch csid 'viewport-box #t
                                                'batch-ability-no-target 'archon-warp
                                                (list cid ttag) 0 #f #f #f)))]
                 [else #f]))
             (when admitted?
               (when (eq? pat-name 'oracle-route-proactive-stasis-ward)
                 (hash-set! mode-ht-sp (cons cid 'oracle-proactive-route) frame))
               (commit-admitted-spell-directive! claims trial-claims sd frame))))
         (for ([(ttag rev-pairs) (in-hash caustic-spray-by-ttag)]
               #:when (> rem-batches 0))
           (define valid-pairs
             (filter (lambda (p) (not (hash-has-key? acted-tags (cdr p))))
                     (reverse rev-pairs)))
           (define spray-tags (remove-duplicates (map cdr valid-pairs) =))
           (when (pair? spray-tags)
             (when (emit-batch!
                    (tactical-command-batch (owner-sid-for (car spray-tags))
                                            (if (= (length spray-tags) 1) 'single-caster 'viewport-type-click) #t
                                            'cast-unit 'caustic-spray
                                            spray-tags ttag #f #f #f))
               (for ([p (in-list valid-pairs)]
                     #:when (hash-has-key? acted-tags (cdr p)))
                 (commit-admitted-spell-directive! claims trial-claims (car p) frame)))))
         (for ([(ttag rev-pairs) (in-hash caster-atk-by-ttag)]
               #:when (> rem-batches 0))
           (define valid-pairs
             (filter (lambda (p) (not (hash-has-key? acted-tags (cdr p))))
                     (reverse rev-pairs)))
           (define atk-tags (remove-duplicates (map cdr valid-pairs) =))
           (when (and (pair? atk-tags)
                      (or (< live-combat 8) (>= (length atk-tags) 4))) ; pro-data: >=4 cohort focus-fire when army>=8
             (when (emit-batch!
                    (tactical-command-batch (owner-sid-for (car atk-tags))
                                            (if (= (length atk-tags) 1) 'single-caster 'viewport-box) #t
                                            'batch-attack-unit 'attack
                                            atk-tags ttag #f #f #f))
               (for ([p (in-list valid-pairs)]
                     #:when (hash-has-key? acted-tags (cdr p)))
                 (commit-admitted-spell-directive! claims trial-claims (car p) frame)))))
         (when (and (> rem-batches 0) (pair? caster-leash-rev))
           (define cl-entries
             (filter (lambda (e) (not (hash-has-key? acted-tags (second e))))
                     (reverse caster-leash-rev)))
           (when (pair? cl-entries)
             (define (entry-pure-caster? t)
               (define u0 (fp-ally-unit-by-tag fp t))
               (and u0 (pure-non-straggler-caster-sym? (uh-sym u0))))
             ;; W68-P0-3: Partition pure-caster CG 3 standoff/pullback entries cleanly from non-caster moves
             ;; so casters NEVER get padded or mixed with frontline Zealots/Bio/Roaches!
             (define-values (pure-cl-entries other-cl-entries)
               (partition (lambda (e) (entry-pure-caster? (second e))) cl-entries))
             (when (and (> rem-batches 0) (pair? pure-cl-entries))
               (define pure-tags0 (map second pure-cl-entries))
               ;; W68-P0-3 FP8 guard: a lone Ghost (counted as combat in FP8) at live-combat >= 8 obeys 96f rear-standoff cooldown
               (define single-ghost-throttled?
                 (and (= (length pure-tags0) 1)
                      (>= live-combat 8) ; pro-data: FP8 single-unit combat gate applies at >= 8 live combat units
                      (let ([u0 (fp-ally-unit-by-tag fp (car pure-tags0))])
                        (and u0
                             (eq? (uh-sym u0) 'ghost)
                             (< (- frame (hash-ref mode-ht-sp (cons (car pure-tags0) 'ghost-single-standoff) -9999)) 96))))) ; governor-param: 96f (4.3s) cooldown prevents lone Ghost FP8 single-unit move spam
               (unless single-ghost-throttled?
                 (define pure-tags pure-tags0)
                 (define fn-p (exact->inexact (length pure-cl-entries)))
                 (define px-cl (fl/ (for/fold ([s 0.0]) ([e (in-list pure-cl-entries)]) (fl+ s (third e))) fn-p))
                 (define py-cl (fl/ (for/fold ([s 0.0]) ([e (in-list pure-cl-entries)]) (fl+ s (fourth e))) fn-p))
                 (when (emit-batch!
                        (tactical-command-batch (owner-sid-for (car pure-tags))
                                                (if (= (length pure-tags) 1) 'single-caster 'viewport-box) #t
                                                'batch-move 'move
                                                pure-tags 0 px-cl py-cl #f))
                   (when (and (= (length pure-tags) 1)
                              (let ([u0 (fp-ally-unit-by-tag fp (car pure-tags))])
                                (and u0 (eq? (uh-sym u0) 'ghost))))
                     (hash-set! mode-ht-sp (cons (car pure-tags) 'ghost-single-standoff) frame))
                   (for ([e (in-list pure-cl-entries)]
                         #:when (hash-has-key? acted-tags (second e)))
                     (define sd0 (first e))
                     (when (eq? (spell-directive-pattern-name sd0) 'oracle-route-proactive-stasis-ward)
                       (hash-set! mode-ht-sp (cons (second e) 'oracle-proactive-route) frame))
                     (commit-admitted-spell-directive! claims trial-claims sd0 frame)))))
             (when (and (> rem-batches 0) (pair? other-cl-entries))
               (define base-cl-tags (map second other-cl-entries))
               (define fn-cl (exact->inexact (length other-cl-entries)))
               (define cl-x (fl/ (for/fold ([s 0.0]) ([e (in-list other-cl-entries)]) (fl+ s (third e))) fn-cl))
               (define cl-y (fl/ (for/fold ([s 0.0]) ([e (in-list other-cl-entries)]) (fl+ s (fourth e))) fn-cl))
               (define padded-cl-tags
                 (if (or (>= (length base-cl-tags) 4) (< live-combat 8)) ; pro-data: >=4 cohort when army>=8
                     base-cl-tags
                     (for/fold ([ts base-cl-tags]) ([u (in-list onscreen-units)])
                       (define ut (uh-tag u))
                       (if (and (< (length ts) 4)
                                (not (memv ut ts))
                                (not (hash-has-key? acted-tags ut))
                                (not (hash-has-key? support-set ut))
                                (not (hash-has-key? IMMOBILE-SIEGED-MODE-SYMS (uh-sym u)))
                                (fl> (uh-weapon-cd-frames u) 0.15)
                                (let-values ([(ux uy) (uh-xy u cl-x cl-y)])
                                  (fl<= (dist2d ux uy cl-x cl-y) 8.0))) ; physics: 8.0t cooling squadmate step-back join
                           (append ts (list ut))
                           ts))))
               (when (and (pair? padded-cl-tags)
                          (or (< live-combat 8) (>= (length padded-cl-tags) 4))
                          (emit-batch!
                           (tactical-command-batch (owner-sid-for (car padded-cl-tags))
                                                   (if (= (length padded-cl-tags) 1) 'single-caster 'viewport-box) #t
                                                   'batch-move 'move
                                                   padded-cl-tags 0 cl-x cl-y #f)))
                 (for ([e (in-list other-cl-entries)]
                       #:when (hash-has-key? acted-tags (second e)))
                   (commit-admitted-spell-directive! claims trial-claims (first e) frame))))))
         ;; W59-P0-3B: Re-lock attack-swing protection for any swing-locked Ravager that did not cast Bile
         (for ([rtid (in-hash-keys swing-locked-ravagers)])
           (unless (hash-has-key? acted-tags rtid)
             (hash-set! acted-tags rtid #t)))
         (run-pass-e1!)
         (run-pass-e0!)
         ;; W68-P0-3: CG 3 Pure-Caster Rear-Standoff Isolation Pass for unacted on-screen casters
         ;; (Ghost/HT/Infestor/Viper/Raven/Disruptor) drifting ahead of -3.5t behind frontline centroid
         ;; or cast-spent (<50e / <75e Viper / on Nova cooldown) ahead of -4.5t!
         (when (and (> rem-batches 0) (pair? enemy-units))
           (define-values (fsx-c fsy-c fcnt-c)
             (for/fold ([sx 0.0] [sy 0.0] [n 0]) ([u (in-list onscreen-units)])
               (define us (uh-sym u))
               (if (and (not (pure-non-straggler-caster-sym? us))
                        (not (memq us '(scv probe drone drone-burrowed mule larva egg))))
                   (let-values ([(ux uy) (uh-xy u scx scy)])
                     (values (fl+ sx ux) (fl+ sy uy) (+ n 1)))
                   (values sx sy n))))
           (when (> fcnt-c 0)
             (define fcx-c (fl/ fsx-c (exact->inexact fcnt-c)))
             (define fcy-c (fl/ fsy-c (exact->inexact fcnt-c)))
             (define-values (ax-ready ay-ready tux-c tuy-c _fx0 _fy0)
               (compute-squad-caster-rear-standoff-anchor fp fcx-c fcy-c map-enemy-x map-enemy-y
                                                          #:standoff-tiles CASTER-REAR-STANDOFF-DEFAULT-TILES))
             (define-values (ax-spent ay-spent _tux1 _tuy1 _fx1 _fy1)
               (compute-squad-caster-rear-standoff-anchor fp fcx-c fcy-c map-enemy-x map-enemy-y
                                                          #:standoff-tiles CASTER-REAR-STANDOFF-SPENT-TILES))
             (define-values (drifting-spent-tags drifting-ready-tags)
               (for/fold ([stags '()] [rtags '()] #:result (values (reverse stags) (reverse rtags)))
                         ([u (in-list onscreen-units)])
                 (define uid (uh-tag u))
                 (define usym (uh-sym u))
                 (cond
                   [(or (<= uid 0)
                        (not (pure-caster-standoff-sym? usym))
                        (hash-has-key? acted-tags uid)
                        (unit-channel-or-swing-locked? st oledger u frame fp ally-upgrades)
                        ;; >=125e spell-ready Viper inside 7.5..14.0t cast window (with 0 enemies <=6.8t) holds cast window!
                        (and (eq? usym 'viper)
                             (fl>= (to-fl (hash-ref u 'energy 0.0) 0.0) 125.0) ; physics: >=125.0e PBomb/Abduct/Cloud ready Viper
                             (let-values ([(vx0 vy0) (uh-xy u fcx-c fcy-c)])
                               (and (not (for/or ([ee (in-list local-enemy-entries)])
                                           (and (not (fp-entry-bldg? ee))
                                                (fl<= (dist2d vx0 vy0 (fp-entry-x ee) (fp-entry-y ee)) 6.8)))) ; physics: 6.8t close-danger pullback threshold
                                    (for/or ([ee (in-list local-enemy-entries)])
                                      (and (not (fp-entry-bldg? ee))
                                           (let ([d0 (dist2d vx0 vy0 (fp-entry-x ee) (fp-entry-y ee))])
                                             (and (fl>= d0 7.5) ; physics: 7.5t inner cast standoff floor
                                                  (fl<= d0 14.0)))))))) ; physics: 14.0t outer cast window horizon
                        ;; W65-P0-1: Yield AA-clear Raven detecting burrowed/cloaked enemies to forward detector escort!
                        (and (eq? usym 'raven)
                             (let-values ([(rx0 ry0) (uh-xy u fcx-c fcy-c)])
                               (and (not (fp-enemy-aa-within? fp rx0 ry0 16.0)) ; physics: 0 enemy AA within 16.0t
                                    (or (for/or ([ee (in-list local-enemy-entries)])
                                          (and (fl<= (dist2d rx0 ry0 (fp-entry-x ee) (fp-entry-y ee)) 18.0)
                                               (or (memq (fp-entry-sym ee) '(lurker-burrowed lurker-mp-burrowed
                                                                             widow-mine-burrowed dark-templar banshee))
                                                   (let ([eu (fp-entry-unit ee)])
                                                     (and (hash? eu)
                                                          (or (eq? (hash-ref eu 'burrowed #f) #t)
                                                              (eq? (hash-ref eu 'is-burrowed #f) #t)
                                                              (memv (hash-ref eu 'cloak 0) '(1 2))))))))
                                        (and (not (caster-cast-spent? u))
                                             (not (fp-enemy-aa-within? fp rx0 ry0 18.0)) ; physics: 0 enemy AA within 18.0t
                                             (fl<= (fl+ (fl* (fl- rx0 fcx-c) tux-c) (fl* (fl- ry0 fcy-c) tuy-c)) 0.5) ; physics: already behind/at centroid
                                             (not (for/or ([ee (in-list local-enemy-entries)])
                                                    (fl<= (dist2d rx0 ry0 (fp-entry-x ee) (fp-entry-y ee)) 16.0)))))))) ; physics: >16.0t pre-contact skips redundant 1-unit APM burn
                        ;; Skip redundant pre-contact 1-unit Ghost rear-drift moves when >=8 combat units exist and 0 enemies are within 16.0t
                        (and (eq? usym 'ghost)
                             (>= live-combat 8) ; pro-data: FP8 single-unit combat gate applies at >= 8 live combat units
                             (let-values ([(gx0 gy0) (uh-xy u fcx-c fcy-c)])
                               (not (for/or ([ee (in-list local-enemy-entries)])
                                      (and (not (fp-entry-bldg? ee))
                                           (fl<= (dist2d gx0 gy0 (fp-entry-x ee) (fp-entry-y ee)) 16.0))))))) ; physics: >16.0t clear of enemy combat units
                    (values stags rtags)]
                   [else
                    (define-values (ux uy) (uh-xy u fcx-c fcy-c))
                    (define proj (fl+ (fl* (fl- ux fcx-c) tux-c) (fl* (fl- uy fcy-c) tuy-c)))
                    (define spent? (caster-cast-spent? u))
                    (cond
                      [(and spent? (fl> proj -4.5)) ; physics: pull cast-spent caster back to 5.0t rear standoff
                       (values (cons uid stags) rtags)]
                      [(fl> proj (fl- 0.0 CASTER-REAR-STANDOFF-MIN-TILES)) ; physics: pull ready caster drifted ahead of -3.5t
                       (values stags (cons uid rtags))]
                      [else (values stags rtags)])])))
             (define all-drift-tags (append drifting-spent-tags drifting-ready-tags))
             (define single-ghost-drift-throttled?
               (and (= (length all-drift-tags) 1)
                    (>= live-combat 8) ; pro-data: FP8 single-unit combat gate applies at >= 8 live combat units
                    (let ([u0 (fp-ally-unit-by-tag fp (car all-drift-tags))])
                      (and u0
                           (eq? (uh-sym u0) 'ghost)
                           (< (- frame (hash-ref mode-ht-sp (cons (car all-drift-tags) 'ghost-single-standoff) -9999)) 96))))) ; governor-param: 96f cooldown prevents lone Ghost FP8 spam
             (when (and (pair? all-drift-tags) (> rem-batches 0) (not single-ghost-drift-throttled?))
               (define use-spent-anch? (pair? drifting-spent-tags))
               (define-values (stx sty)
                 (clamp-vp-pt (if use-spent-anch? ax-spent ax-ready)
                              (if use-spent-anch? ay-spent ay-ready)))
               (when (and (point-in-budget-viewport? budget stx sty)
                          (emit-batch!
                           (tactical-command-batch (owner-sid-for (car all-drift-tags))
                                                   (if (= (length all-drift-tags) 1) 'single-caster 'viewport-box) #t
                                                   'batch-move 'move
                                                   all-drift-tags 0 stx sty #f)))
                 (when (and (= (length all-drift-tags) 1)
                            (let ([u0 (fp-ally-unit-by-tag fp (car all-drift-tags))])
                              (and u0 (eq? (uh-sym u0) 'ghost))))
                   (hash-set! mode-ht-sp (cons (car all-drift-tags) 'ghost-single-standoff) frame))))))
         ;; Post-E2 fragile-flyer AA firing-arc / recent-HP-loss retreat reflex for unacted on-screen flyers
         (for ([u (in-list onscreen-units)])
           (define uid (uh-tag u))
           (define usym (uh-sym u))
           (when (and (> uid 0) (fragile-flyer-type? usym))
             (define eff-pview
               (if (eq? (squad-view-id squad-view) 'detectors-support)
                   (or main-squad-view squad-view)
                   squad-view))
             (define rpt
               (fragile-flyer-aa-retreat-target st fp u map-nat-x map-nat-y frame #:parent-view eff-pview))
             (when (and rpt
                        (> rem-batches 0)
                        (not (hash-has-key? acted-tags uid))
                        (not (hash-has-key? support-set uid))
                        (not (unit-channel-or-swing-locked? st oledger u frame fp ally-upgrades)))
               (define-values (ux0 uy0) (uh-xy u cam-x cam-y))
               (define-values (rtx rty)
                 (viewport-escape-point budget ux0 uy0 (car rpt) (cdr rpt)))
               (cond
                 [(not (point-in-budget-viewport? budget rtx rty))
                  ;; No forward click fits. Reserve this flyer for the
                  ;; frame so mode micro cannot turn it back. No order
                  ;; was issued and no cooldown starts.
                  (hash-set! acted-tags uid #t)]
                 [(fl>= (dist2d ux0 uy0 rtx rty) 1.5) ; physics: >=1.5t meaningful retreat displacement
                  (emit-batch!
                   (tactical-command-batch (owner-sid-for uid) 'single-caster #t
                                           'batch-move 'move
                                           (list uid) 0 rtx rty #f))]))))))

     ;; Run Stimpack & Siege/Lurker/Roach Modes (A + B), then Unit Mode Hysteresis (F), then Low-Priority Depot/Repair (A0b) & Watchdog (A0c)
     (run-stim-modes-and-low-priority!)
     (when (> rem-batches 0)
       (define has-enemy-cyclone-f?
         (for/or ([eu (in-list enemy-units)])
           (and (hash? eu) (eq? (uh-sym eu) 'cyclone))))
       (define mode-pool
         (filter (lambda (u)
                   (define usym (uh-sym u))
                   (and (not (hash-has-key? support-set (uh-tag u)))
                        (not (hash-has-key? acted-tags (uh-tag u)))
                        (if has-enemy-cyclone-f?
                            (not (memq usym
                                       '(siege-tank siege-tank-sieged
                                         lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                                         widow-mine widow-mine-burrowed
                                         liberator liberator-ag)))
                            (not (not (memq usym
                                            '(thor thor-ap hellion hellbat
                                              viking viking-fighter viking-assault
                                              cyclone marauder oracle raven viper armory)))))))
                 onscreen-units))
       (when (pair? mode-pool)
         (define has-viking-f?
           (for/or ([u (in-list mode-pool)])
             (memq (uh-sym u) '(viking viking-fighter viking-assault))))
         (define mode-enemies-all
           (if (or (not has-viking-f?) (null? enemy-bldgs))
               enemy-units
               (append enemy-units enemy-bldgs)))
         (define m-sexps
           (step-unit-mode-micro!
            mode-pool mode-enemies-all
            #:tracker (squad-ability-state-mode-tracker st)
            #:current-frame frame
            #:armory-ready? armory-ready?
            #:carrier-mode 'auto
            #:liberator-range-upg? (not (not (memq 'advanced-ballistics ally-upgrades)))
            #:home-x map-home-x
            #:home-y map-home-y
            #:max-cyclone-locks-per-step 2
            #:burrow-researched? (not (not (memq 'burrow ally-upgrades)))
            #:perception fp
            #:owm-enemy-counts (and (frame-perception? fp) (frame-perception-enemy-counts fp))))
         (attach-unit-mode-sexps! sid scx scy m-sexps acted-tags emit-batch! (lambda () rem-batches)
                                  #:budget budget
                                  #:ability-state st
                                  #:mode-last-ht (squad-ability-state-mode-last-frame-ht st)
                                  #:frame frame
                                  #:fp fp
                                  #:enemy-units mode-enemies-all
                                  #:onscreen-units onscreen-units
                                  #:support-set support-set
                                  #:live-combat live-combat)))
     (run-low-priority-a0b!)
     (run-watchdog-a0c!)

     (values (reverse batches-rev) acted-tags)]))

(define UNIT-MODE-MORPH-SYMS
  '(morph-hellbat morph-hellion morph-viking-assault morph-viking-fighter
    morph-thor-high-impact morph-thor-explosive))

(define (emit-unit-mode-kite-cohort! sid scx scy cyc-kites onscreen-units support-set
                                     live-combat fp budget acted-tags emit-batch! rem-batches-fn)
  (define valid-kites
    (filter (lambda (k) (not (hash-has-key? acted-tags (first k)))) cyc-kites))
  (when (and (> (rem-batches-fn) 0) (pair? valid-kites))
    (define base-ktags (remove-duplicates (map first valid-kites) =))
    (define fn-k (exact->inexact (length valid-kites)))
    (define raw-ktx (fl/ (for/fold ([s 0.0]) ([k (in-list valid-kites)]) (fl+ s (second k))) fn-k))
    (define raw-kty (fl/ (for/fold ([s 0.0]) ([k (in-list valid-kites)]) (fl+ s (third k))) fn-k))
    (define-values (ktx kty)
      (if (not budget)
          (values raw-ktx raw-kty)
          (let* ([cx0 (fairplay-tactical-budget-cam-x budget)]
                 [cy0 (fairplay-tactical-budget-cam-y budget)]
                 [hw0 (flmax 5.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-w budget)) 1.5))] ; physics: 1.5t safe margin
                 [hh0 (flmax 4.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-h budget)) 1.5))])
            (values (flmax (fl- cx0 hw0) (flmin (fl+ cx0 hw0) raw-ktx))
                    (flmax (fl- cy0 hh0) (flmin (fl+ cy0 hh0) raw-kty))))))
    (define-values (ksx ksy kcnt)
      (for/fold ([sx 0.0] [sy 0.0] [n 0]) ([uid (in-list base-ktags)])
        (define u0 (or (and fp (fp-ally-unit-by-tag fp uid))
                       (for/or ([u (in-list onscreen-units)]) (and (= (uh-tag u) uid) u))))
        (if u0
            (let-values ([(ux uy) (uh-xy u0 scx scy)])
              (values (fl+ sx ux) (fl+ sy uy) (+ n 1)))
            (values sx sy n))))
    (define kcx (if (> kcnt 0) (fl/ ksx (exact->inexact kcnt)) scx))
    (define kcy (if (> kcnt 0) (fl/ ksy (exact->inexact kcnt)) scy))
    (define rvx (fl- ktx kcx))
    (define rvy (fl- kty kcy))
    (define pad-ktags
      (if (or (< live-combat 8) (>= (length base-ktags) 4)) ; pro-data: >=4 tether-kite cohort when army>=8
          base-ktags
          (for/fold ([ts base-ktags]) ([u (in-list onscreen-units)])
            (define ut (uh-tag u))
            (define usym (uh-sym u))
            (if (and (< (length ts) 4)
                     (not (memv ut ts))
                     (not (hash-has-key? acted-tags ut))
                     (not (and (hash? support-set) (hash-has-key? support-set ut)))
                     (not (hash-has-key? IMMOBILE-SIEGED-MODE-SYMS usym))
                     (not (memq usym '(scv probe drone drone-burrowed zealot zergling baneling ultralisk hellbat dark-templar)))
                     (fl> (uh-weapon-cd-frames u) 0.15)
                     (let-values ([(ux uy) (uh-xy u kcx kcy)])
                       (and (fl<= (dist2d ux uy kcx kcy) 6.0) ; physics: <=6.0t cooling ranged squadmate pad
                            (fl>= (fl+ (fl* (fl- ktx ux) rvx) (fl* (fl- kty uy) rvy)) 0.0))))
                (append ts (list ut))
                ts))))
    (when (and (or (< live-combat 8) (>= (length pad-ktags) 4))
               (or (not budget) (point-in-budget-viewport? budget ktx kty)))
      (emit-batch!
       (tactical-command-batch sid (if (= (length pad-ktags) 1) 'single-caster 'viewport-box) #t
                               'batch-move 'move pad-ktags 0 ktx kty #f)))))
(define (emit-unit-mode-concussive-cohort! sid scx scy conc-atks onscreen-units enemy-units support-set
                                           live-combat fp budget acted-tags emit-batch! rem-batches-fn)
  (define valid-atks
    (filter (lambda (p) (not (hash-has-key? acted-tags (car p)))) conc-atks))
  (when (and (> (rem-batches-fn) 0) (pair? valid-atks))
    (define has-env? (or (frame-perception? fp) (pair? enemy-units)))
    (define (find-eu ttag)
      (or (and (frame-perception? fp) (fp-enemy-unit-by-tag fp ttag))
          (for/or ([e (in-list enemy-units)]) (and (hash? e) (= (uh-tag e) ttag) e))))
    (define (find-au uid)
      (or (and (frame-perception? fp) (fp-ally-unit-by-tag fp uid))
          (for/or ([u (in-list onscreen-units)]) (and (hash? u) (= (uh-tag u) uid) u))))
    (define cand-ttags (remove-duplicates (map cdr valid-atks) =))
    (define-values (best-tgt best-eu _bscore)
      (for/fold ([bt #f] [beu #f] [bs -1e9]) ([ttag (in-list cand-ttags)])
        (define eu (find-eu ttag))
        (cond
          [(not has-env?)
           (define cnt (for/sum ([p (in-list valid-atks)]) (if (= (cdr p) ttag) 1 0)))
           (if (> cnt bs) (values ttag #f (exact->inexact cnt)) (values bt beu bs))]
          [(not (hash? eu)) (values bt beu bs)]
          [else
           (define-values (ex ey) (uh-xy eu scx scy))
           (define ebuffs (let ([v (hash-ref eu 'buffs '())]) (if (list? v) v '())))
           (define slowed? (or (memv 11 ebuffs) (memq 'marauder-slow ebuffs) (memq 'concussive-shells ebuffs)))
           (define min-md
             (for/fold ([md 999.0]) ([p (in-list valid-atks)])
               (define au (find-au (car p)))
               (if au
                   (let-values ([(ux uy) (uh-xy au scx scy)]) (flmin md (dist2d ux uy ex ey)))
                   (flmin md (dist2d scx scy ex ey)))))
           (if (or (uh-flying? eu)
                   slowed?
                   (fl> min-md 6.5) ; physics: <=6.5t Marauder Concussive fire envelope
                   (and budget (not (point-in-budget-viewport? budget ex ey))))
               (values bt beu bs)
               (let* ([esym (uh-sym eu)]
                      [prio? (memq esym '(zealot stalker adept roach ravager hydralisk queen marauder reaper baneling immortal lurker))]
                      [sc (fl+ (if prio? 200.0 50.0) (fl- 50.0 min-md))])
                 (if (fl> sc bs) (values ttag eu sc) (values bt beu bs))))])))
    (when best-tgt
      (define-values (etx ety) (if best-eu (uh-xy best-eu scx scy) (values scx scy)))
      (define base-mtags
        (remove-duplicates
         (for/fold ([acc '()]) ([p (in-list valid-atks)])
           (define uid (car p))
           (define au (find-au uid))
           (if (or (not best-eu) (not au)
                   (let-values ([(ux uy) (uh-xy au scx scy)]) (fl<= (dist2d ux uy etx ety) 6.5)))
               (cons uid acc)
               acc))
         =))
      (define bio-tags
        (if (or (< live-combat 8) (>= (length base-mtags) 4)) ; pro-data: >=4 Bio focus-fire cohort when army>=8
            base-mtags
            (for/fold ([ts (reverse base-mtags)]) ([u (in-list onscreen-units)])
              (define ut (uh-tag u))
              (define usym (uh-sym u))
              (define max-r (if (eq? usym 'marauder) 6.5 5.5)) ; physics: 6.0t Marauder / 5.0t Marine + 0.5t margin
              (if (and (not (memv ut ts))
                       (not (hash-has-key? acted-tags ut))
                       (not (and (hash? support-set) (hash-has-key? support-set ut)))
                       (memq usym '(marauder marine))
                       (fl<= (uh-weapon-cd-frames u) 5.5) ; physics: ready Bio shooter
                       (let-values ([(ux uy) (uh-xy u etx ety)])
                         (fl<= (dist2d ux uy etx ety) max-r)))
                  (append ts (list ut))
                  ts))))
      (when (and (pair? bio-tags) (or (< live-combat 8) (>= (length bio-tags) 4)))
        (emit-batch!
         (tactical-command-batch sid (if (= (length bio-tags) 1) 'single-caster 'viewport-box) #t
                                 'batch-attack-unit 'attack bio-tags best-tgt #f #f #f))))))

(define (attach-unit-mode-sexps! sid scx scy m-sexps acted-tags emit-batch! rem-batches-fn
                                 #:budget [budget #f]
                                 #:ability-state [ability-state #f]
                                 #:mode-last-ht [mode-last-ht #f]
                                 #:frame [frame 0]
                                 #:fp [fp #f]
                                 #:enemy-units [enemy-units '()]
                                 #:onscreen-units [onscreen-units '()]
                                 #:support-set [support-set #f]
                                 #:live-combat [live-combat 0])
  ;; Group identical no-target morphs & burrows into batched commands; coalesce Cyclone tether-kite & Bio Concussive
  (define switch-ht
    (and (squad-ability-state? ability-state)
         (squad-ability-state-mode-switch-last-frame-ht ability-state)))
  (define eff-mode-ht (or mode-last-ht switch-ht))
  (define (morph-zero-valid-target-bypass? uid ab)
    (and (pair? enemy-units)
         (case ab
           [(morph-viking-fighter)
            (or (for/and ([eu (in-list enemy-units)])
                  (uh-flying? eu))
                (and (or (not eff-mode-ht)
                         (>= (- frame (hash-ref eff-mode-ht uid -9999)) 16)) ; physics: 16f morph animation debounce
                     (for/or ([eu (in-list enemy-units)])
                       (or (uh-flying? eu)
                           (memq (uh-sym eu) '(colossus viper brood-lord broodlord tempest carrier battlecruiser))))))]
           [(morph-viking-assault)
            (for/and ([eu (in-list enemy-units)])
              (and (not (uh-flying? eu))
                   (not (memq (uh-sym eu) '(colossus viper brood-lord broodlord tempest)))))]
           [else #f])))
  (define (onscreen-unit-by-tag uid)
    (for/or ([u (in-list onscreen-units)])
      (and (hash? u) (= (uh-tag u) uid) u)))
  (define (dwell-ok? uid ab)
    (cond
      [(not (or eff-mode-ht switch-ht)) #t]
      [(memq ab '(widow-mine-unburrow unburrow-widow-mine))
       (define pf (if eff-mode-ht (hash-ref eff-mode-ht uid -9999) -9999))
       (define wu (onscreen-unit-by-tag uid))
       (define wm-trk (and (squad-ability-state? ability-state)
                           (squad-ability-state-mode-tracker ability-state)))
       (if (and wu (widow-mine-reloading? wu))
           (let-values ([(wx0 wy0) (uh-xy wu scx scy)])
             (or (widow-mine-emergency-survival-unburrow? wu fp wx0 wy0 enemy-units)
                 (and (or (< frame pf) (>= (- frame pf) 22)) ; physics: 22f debounce before post-shot reload unburrow
                      (widow-mine-reload-unburrow-safe? eff-mode-ht fp frame wu wx0 wy0 enemy-units))))
           (widow-mine-358f-dwell-ok? eff-mode-ht switch-ht uid frame wm-trk))]
      [(memq ab '(widow-mine-burrow burrow-widow-mine))
       (define pf (if eff-mode-ht (hash-ref eff-mode-ht uid -9999) -9999))
       (or (< frame pf) (>= (- frame pf) SIEGE-REENTER-DWELL-MIN-FRAMES))]
      [(memq ab '(morph-liberator-ag morph-liberator-aa liberator-ag liberator-aa
                  siege-mode unsiege lurker-burrow lurker-unburrow))
       (define pf (if eff-mode-ht (hash-ref eff-mode-ht uid -9999) -9999))
       (or (< frame pf) (>= (- frame pf) SIEGE-MODE-DWELL-MIN-FRAMES))]
      [(memq ab UNIT-MODE-MORPH-SYMS)
       (define pf
         (max (if eff-mode-ht (hash-ref eff-mode-ht uid -9999) -9999)
              (if switch-ht (hash-ref switch-ht uid -9999) -9999)))
       (or (< frame pf)
           (morph-zero-valid-target-bypass? uid ab)
           (>= (- frame pf) UNIT-MODE-MORPH-DWELL-MIN-FRAMES))]
      [else #t]))
  (define (record-dwell! uid ab)
    (when (memq ab '(morph-liberator-ag morph-liberator-aa liberator-ag liberator-aa
                     siege-mode unsiege lurker-burrow lurker-unburrow
                     widow-mine-burrow widow-mine-unburrow
                     burrow-widow-mine unburrow-widow-mine))
      (when eff-mode-ht (hash-set! eff-mode-ht uid frame)))
    (when (memq ab UNIT-MODE-MORPH-SYMS)
      (when eff-mode-ht (hash-set! eff-mode-ht uid frame))
      (when switch-ht (hash-set! switch-ht uid frame))))
  (define morph-groups (make-hasheq))
  (define cyc-kites-rev '())
  (define conc-atks-rev '())
  (define lock-casts 0)
  (for ([sx (in-list m-sexps)])
    (when (pair? sx)
      (define head (first sx))
      (define len (length sx))
      (cond
        [(and (memq head '(move kite retreat)) (= len 4))
         (define uid (second sx))
         (define tx (third sx))
         (define ty (fourth sx))
         (when (and (exact-positive-integer? uid) (real? tx) (real? ty)
                    (not (hash-has-key? acted-tags uid)))
           (set! cyc-kites-rev (cons (list uid (to-fl tx scx) (to-fl ty scy)) cyc-kites-rev)))]
        ;; Counter-Cyclone Lock-On transport pickup `(transport-juggle tr-id (list uid) tx ty)`
        [(and (eq? head 'transport-juggle) (>= len 3))
         (define tr-id (second sx))
         (define ptags (third sx))
         (define uid (and (pair? ptags) (car ptags)))
         (when (and (> (rem-batches-fn) 0)
                    (exact-positive-integer? tr-id)
                    (exact-positive-integer? uid)
                    (not (hash-has-key? acted-tags tr-id))
                    (not (hash-has-key? acted-tags uid)))
           (define tr-u (or (and (frame-perception? fp) (fp-ally-unit-by-tag fp tr-id))
                            (onscreen-unit-by-tag tr-id)))
           (define vu (or (and (frame-perception? fp) (fp-ally-unit-by-tag fp uid))
                          (onscreen-unit-by-tag uid)))
           (when (and tr-u vu
                      (transport-can-board? tr-u (uh-sym vu))
                      (or (not budget)
                          (let-values ([(trx try) (uh-xy tr-u scx scy)]
                                       [(vx vy) (uh-xy vu scx scy)])
                            (and (point-in-budget-viewport? budget trx try)
                                 (point-in-budget-viewport? budget vx vy)))))
             (when (emit-batch!
                    (tactical-command-batch sid 'single-caster #t
                                            'cast-unit 'load
                                            (list tr-id) uid #f #f #f))
               (hash-set! acted-tags uid #t))))]
        [(and (eq? head 'attack-unit) (= len 3))
         (define uid (second sx))
         (define tgt (third sx))
         (when (and (exact-positive-integer? uid) (exact-positive-integer? tgt)
                    (not (hash-has-key? acted-tags uid)))
           (set! conc-atks-rev (cons (cons uid tgt) conc-atks-rev)))]
        ;; 2-elem or 4-elem `(burrow-down uid [ab-sym ab-id])` / `(burrow-up uid [ab-sym ab-id])`
        [(and (memq head '(burrow-down burrow-up)) (>= len 2))
         (define uid (second sx))
         (when (and (exact-positive-integer? uid) (not (hash-has-key? acted-tags uid)))
           (define ab-sym
             (if (and (>= len 3) (symbol? (third sx)) (not (eq? (third sx) 'unit-mode-micro)))
                 (third sx)
                 head))
           (when (dwell-ok? uid ab-sym)
             (hash-set! morph-groups ab-sym (cons uid (hash-ref morph-groups ab-sym '())))))]
        [(and (eq? head 'cast-spell) (>= len 3))
         (define uid (second sx))
         (define ab (third sx))
         (when (and (exact-positive-integer? uid)
                    (symbol? ab)
                    (not (hash-has-key? acted-tags uid))
                    (dwell-ok? uid ab))
           (cond
             ;; 3-element `(cast-spell uid ab)` no-target morph toggle
             [(= len 3)
              (hash-set! morph-groups ab (cons uid (hash-ref morph-groups ab '())))]
             ;; 4-element `(cast-spell uid ab tgt)` unit-target ability (e.g. Lock-On <= 2/step or Widow Mine attack)
             [(= len 4)
              (define tgt (fourth sx))
              (when (and (> (rem-batches-fn) 0)
                         (exact-positive-integer? tgt)
                         (or (not (eq? ab 'lock-on)) (< lock-casts 2))) ; pro-data: <=2 Cyclone Lock-On casts/step
                (when (eq? ab 'lock-on) (set! lock-casts (+ lock-casts 1)))
                (record-dwell! uid ab)
                (emit-batch!
                 (tactical-command-batch sid 'single-caster #t
                                         'cast-unit ab
                                         (list uid) tgt #f #f #f)))]
             ;; 5-element `(cast-spell uid 'morph-liberator-ag tx ty)` point-target mode/ability
             [(= len 5)
              (define tx (fourth sx))
              (define ty (fifth sx))
              (define ftx (to-fl tx scx))
              (define fty (to-fl ty scy))
              (when (and (> (rem-batches-fn) 0)
                         (real? tx) (real? ty)
                         (or (not budget) (point-in-budget-viewport? budget ftx fty)))
                (record-dwell! uid ab)
                (emit-batch!
                 (tactical-command-batch sid 'single-caster #t
                                         'cast-point ab
                                         (list uid) 0
                                         ftx fty
                                         #f)))]
             [else (void)]))]
        [else (void)])))
  (for ([(ab tags-rev) (in-hash morph-groups)]
        #:when (> (rem-batches-fn) 0))
    (define clean-tags
      (filter (lambda (uid) (not (hash-has-key? acted-tags uid)))
              (remove-duplicates (reverse tags-rev) =)))
    (when (pair? clean-tags)
      (for ([uid (in-list clean-tags)])
        (record-dwell! uid ab))
      (emit-batch!
       (tactical-command-batch sid 'viewport-type-click #t
                               'batch-ability-no-target ab
                               clean-tags 0 #f #f #f))))
  (emit-unit-mode-kite-cohort! sid scx scy (reverse cyc-kites-rev) onscreen-units support-set
                               live-combat fp budget acted-tags emit-batch! rem-batches-fn)
  (emit-unit-mode-concussive-cohort! sid scx scy (reverse conc-atks-rev) onscreen-units enemy-units support-set
                                     live-combat fp budget acted-tags emit-batch! rem-batches-fn))

;; -----------------------------------------------------------------------------
;; 5. Detector, Support Escort & Overlord Vision Tether
;; -----------------------------------------------------------------------------

(define (step-detector-support-tether! st fp det-view squad-views tether-map budget oledger
                                       #:acted-tags [already-acted #f])
  (cond
    [(not det-view) '()]
    [else
     (define frame (fairplay-tactical-budget-frame budget))
     (ensure-transport-tracker-synced! st fp frame)
     (define-values (fb-home-x fb-home-y fb-nat-x fb-nat-y fb-enemy-x fb-enemy-y)
       (resolve-map-home-and-enemy-xy fp))
     (define nav-meta (and (hash? tether-map) (hash-ref tether-map 0 #f)))
     (define map-home-x
       (to-fl (or (and (hash? nav-meta) (hash-ref nav-meta 'base-x #f)) fb-home-x) fb-home-x))
     (define map-home-y
       (to-fl (or (and (hash? nav-meta) (hash-ref nav-meta 'base-y #f)) fb-home-y) fb-home-y))
     (define map-nat-x
       (to-fl (or (and (hash? nav-meta) (hash-ref nav-meta 'nat-x #f)) fb-nat-x) fb-nat-x))
     (define map-nat-y
       (to-fl (or (and (hash? nav-meta) (hash-ref nav-meta 'nat-y #f)) fb-nat-y) fb-nat-y))
     (define map-enemy-x
       (to-fl (or (and (hash? nav-meta) (hash-ref nav-meta 'enemy-x #f)) fb-enemy-x) fb-enemy-x))
     (define map-enemy-y
       (to-fl (or (and (hash? nav-meta) (hash-ref nav-meta 'enemy-y #f)) fb-enemy-y) fb-enemy-y))
     (define raw-enemy-nat-x
       (and (hash? nav-meta) (hash-ref nav-meta 'enemy-nat-x #f)))
     (define raw-enemy-nat-y
       (and (hash? nav-meta) (hash-ref nav-meta 'enemy-nat-y #f)))
     (define raw-enemy-third-x
       (and (hash? nav-meta) (hash-ref nav-meta 'enemy-third-x #f)))
     (define raw-enemy-third-y
       (and (hash? nav-meta) (hash-ref nav-meta 'enemy-third-y #f)))
     (define nav-confirmed-geysers
       (let ([cg (and (hash? nav-meta) (hash-ref nav-meta 'confirmed-enemy-geysers -1))])
         (if (exact-integer? cg) cg -1)))
     (define nav-owm-entropy
       (to-fl (and (hash? nav-meta) (hash-ref nav-meta 'owm-tech-entropy 0.0)) 0.0))
     (define eff-scout-state
       (or (and (hash? nav-meta) (hash-ref nav-meta 'scout-state #f))
           (squad-ability-overlord-scout-state st)))
     (define main-sv
       (for/or ([sv (in-list squad-views)])
         (and (eq? (squad-view-id sv) 'main-army) (pair? (squad-view-unit-tags sv)) sv)))
     (define home-sv
       (for/or ([sv (in-list squad-views)])
         (and (eq? (squad-view-id sv) 'home-defense) (pair? (squad-view-unit-tags sv)) sv)))
     (define parent-view (or main-sv home-sv))
     (define enemy-cloak-or-burrow-risk?
       (or (and (hash? nav-meta) (eq? (hash-ref nav-meta 'cloak-risk? #f) #t))
           (pair? (frame-perception-enemy-cloaked-or-burrowed fp))
           (let* ([eg (frame-perception-enemy-all-grid fp)]
                  [ev (spatial-grid-entries eg)])
             (for/or ([i (in-range (spatial-grid-count eg))])
               (memq (fp-entry-sym (vector-ref ev i))
                     '(ghost banshee dark-templar widow-mine widow-mine-burrowed
                       lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                       mothership ghost-academy dark-shrine lurker-den lurker-den-mp))))))
     (define ally-ths-det
       (append (frame-perception-ally-completed-ths fp) (frame-perception-ally-ths fp)))
     (define home-undetected-stealth-xy
       (for/or ([ce (in-list (frame-perception-enemy-cloaked-or-burrowed fp))])
         (define ch (if (fp-entry? ce) (fp-entry-unit ce) ce))
         (define csym (and (hash? ch) (uh-sym ch)))
         (and (hash? ch)
              (not (memq csym '(creep-tumor creep-tumor-burrowed creep-tumor-queen)))
              (let-values ([(sx sy) (uh-xy ch map-home-x map-home-y)])
                (define attacking-home?
                  (or (and home-sv
                           (fl<= (dist2d sx sy (squad-view-centroid-x home-sv) (squad-view-centroid-y home-sv)) 22.0)) ; physics: 22.0t home-defense engagement radius
                      (fl<= (dist2d sx sy map-home-x map-home-y) 24.0) ; physics: 24.0t Main base defense perimeter
                      (fl<= (dist2d sx sy map-nat-x map-nat-y) 24.0) ; physics: 24.0t Natural base defense perimeter
                      (for/or ([th (in-list ally-ths-det)])
                        (define thh (if (fp-entry? th) (fp-entry-unit th) th))
                        (let-values ([(bx by) (uh-xy thh map-home-x map-home-y)])
                          (fl<= (dist2d sx sy bx by) 22.0))))) ; physics: 22.0t own-base defense perimeter
                (define covered-by-static-det?
                  (for/or ([de (in-list (frame-perception-ally-detectors fp))])
                    (define dh (if (fp-entry? de) (fp-entry-unit de) de))
                    (and (hash? dh)
                         (memq (uh-sym dh) '(photon-cannon missile-turret spore-crawler))
                         (let-values ([(dx0 dy0) (uh-xy dh 0.0 0.0)])
                           (fl<= (dist2d sx sy dx0 dy0) 10.5))))) ; physics: 11.0t static detector radius minus 0.5t margin
                (and attacking-home? (not covered-by-static-det?) (cons sx sy))))))
     ;; Separate Ravens, recharging Vipers, mobile detectors (Observer/Overseer), combat transports, and passive Zerg Overlords
     (define raven-tags '())
     (define viper-consume-units '())
     (define mobile-det-tags '())
     (define transport-units '())
     (define overlord-units '())
     (for ([t (in-list (squad-view-unit-tags det-view))]
           #:when (not (and already-acted (hash-has-key? already-acted t))))
       (define u (fp-ally-unit-by-tag fp t))
       (when u
         (define sym (uh-sym u))
         (cond
           [(eq? sym 'overlord)
            (set! overlord-units (cons u overlord-units))]
           [(memq sym '(warp-prism warp-prism-phasing medivac overlord-transport))
            (set! transport-units (cons u transport-units))]
           [(eq? sym 'raven)
            (set! raven-tags (cons t raven-tags))]
           [(eq? sym 'viper)
            (set! viper-consume-units (cons u viper-consume-units))]
           [else
            (set! mobile-det-tags (cons t mobile-det-tags))])))
     (void tether-map)

     (define out '())
     (define acted-transports (make-hasheqv))

     ;; 0. On-Screen Combat Transport Backswing Rescue & Safe Drop
     (when (and (pair? transport-units)
                (fairplay-tactical-budget-camera-fixated? budget)
                (> (fairplay-tactical-budget-max-onscreen-batches budget) 0))
       (define ref-x (if parent-view (squad-view-centroid-x parent-view) (fairplay-tactical-budget-cam-x budget)))
       (define ref-y (if parent-view (squad-view-centroid-y parent-view) (fairplay-tactical-budget-cam-y budget)))
       (define local-ally-entries
         (fp-grid-query-radius (frame-perception-ally-all-grid fp) ref-x ref-y 16.0)) ; physics: 16t rescue scan
       (define local-enemy-entries
         (fp-grid-query-radius (frame-perception-enemy-all-grid fp) ref-x ref-y 18.0)) ; physics: 18t threat scan
       (define ally-hashes
         (for/list ([ae (in-list local-ally-entries)] #:when (not (fp-entry-bldg? ae)))
           (fp-entry-unit ae)))
       (define enemy-hashes
         (map fp-entry-unit local-enemy-entries))
       ;; A transport can also be present in the local grid.
       (define local-tags (for/hasheqv ([u (in-list transport-units)]) (values (uh-tag u) #t)))
       (define det-fleet-dirs
         (plan-transport-fleet-micro
          (append transport-units
                  (filter (lambda (u) (not (hash-ref local-tags (uh-tag u) #f))) ally-hashes))
          enemy-hashes
          #:tracker (squad-ability-state-transport-tracker st)
          #:current-frame frame
          #:home-x map-home-x
          #:home-y map-home-y))
       (define det-fleet-by-tag (make-hasheqv))
       (for ([fd (in-list det-fleet-dirs)])
         (define ftag (transport-directive-transport-tag fd))
         (when (and (> ftag 0) (not (hash-has-key? det-fleet-by-tag ftag)))
           (hash-set! det-fleet-by-tag ftag fd)))
       (for ([tr-u (in-list transport-units)]
             #:when (< (length out) (fairplay-tactical-budget-max-onscreen-batches budget)))
         (define tr-id (uh-tag tr-u))
         (define-values (trx try) (uh-xy tr-u ref-x ref-y))
         (when (and (> tr-id 0) (point-in-budget-viewport? budget trx try))
           (define dir (hash-ref det-fleet-by-tag tr-id #f))
           (when dir
             (define dkind (transport-directive-action dir))
             (define dreason (transport-directive-reason dir))
             (cond
               [(eq? dkind 'load-unit)
                (define vtag (transport-directive-target-tag dir))
                (define vu (and (> vtag 0) (fp-ally-unit-by-tag fp vtag)))
                (when (and vu (not (and already-acted (hash-has-key? already-acted vtag))))
                  (define-values (vx vy) (uh-xy vu trx try))
                  (define hp (to-fl (hash-ref vu 'hp 50.0) 50.0))
                  (define mhp (flmax 1.0 (to-fl (hash-ref vu 'max-hp hp) hp)))
                  (define sh (to-fl (hash-ref vu 'shield 0.0) 0.0))
                  (define msh (flmax 0.0 (to-fl (hash-ref vu 'max-shield sh) sh)))
                  (define ehp-frac (fl/ (fl+ hp sh) (flmax 1.0 (fl+ mhp msh))))
                  (define wcd (uh-weapon-cd-frames vu))
                  (when (and (point-in-budget-viewport? budget vx vy)
                             (or (not (not (memq dreason INTENTIONAL-TRANSPORT-PICKUP-REASONS)))
                                 (fl<= ehp-frac EMERGENCY-SAVE-EHP-FRAC)
                                 (fl>= wcd READY-WEAPON-PICKUP-MIN-CD)))
                    (hash-set! acted-transports tr-id #t)
                    (when already-acted (hash-set! already-acted vtag #t))
                    (set! out
                          (cons (tactical-command-batch 'detectors-support 'single-caster #t
                                                        'cast-unit 'load
                                                        (list tr-id) vtag #f #f #f)
                                out))))]
               [(memq dkind '(transport-drop-moving drop-moving))
                (define drop-ab (transport-unload-ability-sym (uh-sym tr-u)))
                (hash-set! acted-transports tr-id #t)
                (set! out
                      (cons (tactical-command-batch 'detectors-support 'single-caster #t
                                                    'cast-unit drop-ab
                                                    (list tr-id) tr-id #f #f #f)
                            out))]
               [(memq dkind '(transport-drop-point unload-at))
                (define dtx (to-fl (transport-directive-tx dir) trx))
                (define dty (to-fl (transport-directive-ty dir) try))
                (define drop-ab (transport-unload-ability-sym (uh-sym tr-u)))
                (when (point-in-budget-viewport? budget dtx dty)
                  (hash-set! acted-transports tr-id #t)
                  (set! out
                        (cons (tactical-command-batch 'detectors-support 'single-caster #t
                                                      'cast-point drop-ab
                                                      (list tr-id) 0 dtx dty #f)
                              out)))]
               [(memq dkind '(morph-warp-prism-phasing warp-prism-phasing phase))
                (hash-set! acted-transports tr-id #t)
                (set! out
                      (cons (tactical-command-batch 'detectors-support 'single-caster #t
                                                    'batch-ability-no-target 'morph-warp-prism-phasing
                                                    (list tr-id) 0 #f #f #f)
                            out))]
               [(memq dkind '(morph-warp-prism-transport warp-prism-transport unphase))
                (define tr-hp0 (to-fl (hash-ref tr-u 'hp 80.0) 80.0))
                (define tr-mhp0 (flmax 1.0 (to-fl (hash-ref tr-u 'max-hp 80.0) 80.0)))
                (define tr-sh0 (to-fl (hash-ref tr-u 'shield 0.0) 0.0))
                (define tr-msh0 (flmax 0.0 (to-fl (hash-ref tr-u 'max-shield tr-sh0) tr-sh0)))
                (define tr-ehp0 (fl/ (fl+ tr-hp0 tr-sh0) (flmax 1.0 (fl+ tr-mhp0 tr-msh0))))
                (when (or (memq dreason '(warp-prism-unphase-emergency-save
                                          cliff-ladder-unphase-for-pickup
                                          raid-evac-unphase
                                          storm-bus-unphase-pickup))
                          (fl<= tr-ehp0 0.55) ; physics: <=55% EHP fragile phasing Warp Prism unphase
                          (fp-enemy-aa-within? fp trx try 9.5)) ; physics: <=9.5t enemy AA closes on phased Prism
                  (hash-set! acted-transports tr-id #t)
                  (set! out
                        (cons (tactical-command-batch 'detectors-support 'single-caster #t
                                                      'batch-ability-no-target 'morph-warp-prism-transport
                                                      (list tr-id) 0 #f #f #f)
                              out)))]
               [(memq dkind '(medivac-boost ignite-afterburners))
                (hash-set! acted-transports tr-id #t)
                (set! out
                      (cons (tactical-command-batch 'detectors-support 'single-caster #t
                                                    'batch-ability-no-target 'medivac-boost
                                                    (list tr-id) 0 #f #f #f)
                            out))]
               [(and (memq dkind '(approach-save-pickup move-to-drop hold-and-reposition))
                     (not (and (eq? (uh-sym tr-u) 'medivac)
                               (not (eq? dkind 'approach-save-pickup))
                               (not (eq? dreason 'escape-anti-air))
                               (fl<= (+ (to-fl (hash-ref tr-u 'cargo-space-taken 0) 0.0)
                                        (if (pair? (hash-ref tr-u 'passengers #f)) 1.0 0.0))
                                     0.0))) ; physics: 0-cargo escort Medivac uses 1b Scan-Move (19) auto-heal tether
                     (not (and (eq? (uh-sym tr-u) 'medivac)
                               (eq? dreason 'cliff-ladder-approach)
                               parent-view
                               (pair? (frame-perception-enemy-cloaked-or-burrowed fp))))) ; physics: keep Scan-Move bio heal during active stealth contact
                (define hw-s (flmax 5.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-w budget)) 1.5)))
                (define hh-s (flmax 4.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-h budget)) 1.5)))
                (define cx0 (fairplay-tactical-budget-cam-x budget))
                (define cy0 (fairplay-tactical-budget-cam-y budget))
                (define dtx (flmax (fl- cx0 hw-s) (flmin (fl+ cx0 hw-s) (to-fl (transport-directive-tx dir) trx))))
                (define dty (flmax (fl- cy0 hh-s) (flmin (fl+ cy0 hh-s) (to-fl (transport-directive-ty dir) try))))
                (when (point-in-budget-viewport? budget dtx dty)
                  (hash-set! acted-transports tr-id #t)
                  (set! out
                        (cons (tactical-command-batch 'detectors-support 'single-caster #t
                                                      'batch-move 'move
                                                      (list tr-id) 0 dtx dty #f)
                              out)))]
               [else (void)])))))

     ;; Partition unacted transports separately (NEVER append Medivac/WarpPrism into near-stealth mobile-det-tags!)
     (define unacted-medivac-tags '())
     (define unacted-prism-tags '())
     (for ([tr-u (in-list transport-units)])
       (define tr-id (uh-tag tr-u))
       (when (and (> tr-id 0)
                  (not (hash-has-key? acted-transports tr-id))
                  (not (transport-channeling-unload? tr-u)))
         (case (uh-sym tr-u)
           [(medivac)
            (set! unacted-medivac-tags (cons tr-id unacted-medivac-tags))]
           [(warp-prism overlord-transport)
            (set! unacted-prism-tags (cons tr-id unacted-prism-tags))]
           [else (void)])))

     (define rem-off-det (fairplay-tactical-budget-max-offscreen-batches budget))
     (define (onscreen-batches-used)
       (for/sum ([b (in-list out)])
         (if (tactical-command-batch-requires-viewport? b) 1 0)))

     (define (try-emit-det-pos! kind ab-sym raw-tags tx ty
                                #:urgent? [urgent? #f]
                                #:max-proj [max-proj #f]
                                #:pcx [pcx0 map-home-x] #:pcy [pcy0 map-home-y]
                                #:ux0 [ux-d 0.0] #:uy0 [uy-d 0.0]
                                #:escort-role [escort-role 'detector]
                                #:is-true-detector? [is-true-detector? #f])
       (define tags (remove-duplicates raw-tags =))
       (when (pair? tags)
         (define mode-ht-det (squad-ability-state-mode-last-frame-ht st))
         (define use-det-slot? (memq escort-role '(detector detector-retreat)))
         (define prev-off-f
           (if use-det-slot?
               (squad-ability-state-detector-last-offscreen-frame st)
               (hash-ref mode-ht-det (cons 'escort-off-frame escort-role) -9999)))
         (define prev-last-x
           (if use-det-slot?
               (squad-ability-state-detector-last-x st)
               (hash-ref mode-ht-det (cons 'escort-last-x escort-role) -999.0)))
         (define prev-last-y
           (if use-det-slot?
               (squad-ability-state-detector-last-y st)
               (hash-ref mode-ht-det (cons 'escort-last-y escort-role) -999.0)))
         (define fix? (fairplay-tactical-budget-camera-fixated? budget))
         (define cx0 (fairplay-tactical-budget-cam-x budget))
         (define cy0 (fairplay-tactical-budget-cam-y budget))
         (define vis-tags
           (if fix?
               (filter (lambda (t)
                         (define u (fp-ally-unit-by-tag fp t))
                         (and u (let-values ([(ux uy) (uh-xy u cx0 cy0)])
                                  (point-in-budget-viewport? budget ux uy))))
                       tags)
               '()))
         (define-values (eff-on-tx eff-on-ty)
           (if urgent? (urgent-detector-point budget tx ty) (values tx ty)))
         (cond
           [(and fix?
                 (pair? vis-tags)
                 (< (onscreen-batches-used) (fairplay-tactical-budget-max-onscreen-batches budget))
                 (point-in-budget-viewport? budget eff-on-tx eff-on-ty))
            (unless (and (in-progress-order-ledger? oledger)
                         (for/and ([t (in-list vis-tags)])
                           (order-ledger-redundant-p2-reissue? oledger t ab-sym 0 eff-on-tx eff-on-ty frame)))
              (set! out
                    (cons (tactical-command-batch 'detectors-support 'viewport-type-click #t
                                                  kind ab-sym vis-tags 0 eff-on-tx eff-on-ty #f)
                          out)))]
           [(and (> rem-off-det 0)
                 (or urgent?
                     (>= (- frame prev-off-f)
                         OFFSCREEN-DETECTOR-CD-FRAMES)))
            (define qx0 (quantize-minimap tx))
            (define qy0 (quantize-minimap ty))
            (define-values (qx qy)
              (if (and max-proj
                       (fl> (fl+ (fl* (fl- qx0 pcx0) ux-d) (fl* (fl- qy0 pcy0) uy-d)) max-proj))
                  (values (quantize-minimap (fl- tx (fl* OFFSCREEN-MINIMAP-GRID ux-d)))
                          (quantize-minimap (fl- ty (fl* OFFSCREEN-MINIMAP-GRID uy-d))))
                  (values qx0 qy0)))
            (define any-far?
              (for/or ([t (in-list tags)])
                (define u (fp-ally-unit-by-tag fp t))
                (and u (let-values ([(ux uy) (uh-xy u pcx0 pcy0)])
                         (fl>= (dist2d ux uy qx qy) (if urgent? 2.0 DETECTOR-LEASH-DEADBAND-TILES)))))) ; physics: 2.0t urgent flee deadband
            (define any-stranded-14t?
              (and is-true-detector?
                   (for/or ([t (in-list tags)])
                     (define u (fp-ally-unit-by-tag fp t))
                     (and u (let-values ([(ux uy) (uh-xy u pcx0 pcy0)])
                              (fl>= (dist2d ux uy qx qy) 14.0)))))) ; physics: >=14.0t stranded mobile detector bypasses target-delta deadband
            (when (and any-far?
                       (or urgent?
                           any-stranded-14t?
                           (fl>= (dist2d qx qy prev-last-x prev-last-y)
                                 DETECTOR-LEASH-DEADBAND-TILES)))
              (set! rem-off-det (- rem-off-det 1))
              (if use-det-slot?
                  (begin
                    (set-squad-ability-state-detector-last-offscreen-frame! st frame)
                    (set-squad-ability-state-detector-last-x! st qx)
                    (set-squad-ability-state-detector-last-y! st qy))
                  (begin
                    (hash-set! mode-ht-det (cons 'escort-off-frame escort-role) frame)
                    (hash-set! mode-ht-det (cons 'escort-last-x escort-role) qx)
                    (hash-set! mode-ht-det (cons 'escort-last-y escort-role) qy)))
              (set! out
                    (cons (tactical-command-batch 'detectors-support 'control-group #f
                                                  kind ab-sym tags 0 qx qy #f)
                          out)))]
           [else (void)])))

     ;; 1a0. Recharging Vipers (<150e in detectors-support): cast on-screen Consume (2073/290) when
     ;;      both Viper & healthy Zerg structure (HP >= 400 & ratio >= 0.60) are in viewport, else steer <= 5.5t
     (when (and (pair? viper-consume-units)
                (for/or ([vu0 (in-list viper-consume-units)])
                  (and (> (uh-tag vu0) 0)
                       (fl< (to-fl (hash-ref vu0 'energy 0.0) 0.0) 150.0) ; physics: <150.0e target recharge threshold
                       (or (> rem-off-det 0)
                           (and (fairplay-tactical-budget-camera-fixated? budget)
                                (let-values ([(vx0 vy0) (uh-xy vu0 map-home-x map-home-y)])
                                  (point-in-budget-viewport? budget vx0 vy0)))))))
       (define ag-vc (frame-perception-ally-all-grid fp))
       (define av-vc (spatial-grid-entries ag-vc))
       (define det-claims (squad-ability-state-claims st))
       (define safe-consume-bldgs
         (for/fold ([acc '()]) ([i (in-range (spatial-grid-count ag-vc))])
           (define ae (vector-ref av-vc i))
           (define asym (fp-entry-sym ae))
           (define bh (and (fp-entry-bldg? ae)
                           (not (memq asym '(creep-tumor creep-tumor-burrowed creep-tumor-queen)))
                           (fp-entry-unit ae)))
           (define bsc (if (hash? bh) (zerg-healthy-consume-bldg-score bh) 0.0))
           (if (and (fl> bsc 0.0)
                    (> (uh-tag bh) 0)
                    (not (fp-active-enemy-combat-within? fp (fp-entry-x ae) (fp-entry-y ae) 12.0))) ; physics: 12.0t enemy-free Consume zone
               (cons (list bh (fp-entry-x ae) (fp-entry-y ae) bsc) acc)
               acc)))
       (when (pair? safe-consume-bldgs)
         (for ([vu (in-list viper-consume-units)])
           (define vid (uh-tag vu))
           (define ven (to-fl (hash-ref vu 'energy 0.0) 0.0))
           (define v-channeling?
             (or (memv (hash-ref vu 'order-ability-id 0) '(290 2069 2073)) ; physics: SC2 290/2069/2073 ViperConsume
                 (for/or ([o (in-list (let ([v (hash-ref vu 'orders '())]) (if (list? v) v '())))])
                   (and (hash? o) (memv (hash-ref o 'ability-id 0) '(290 2069 2073))))))
           (when (and (> vid 0) (fl< ven 150.0) (not v-channeling?)) ; physics: <150.0e target recharge threshold
             (define-values (vx vy) (uh-xy vu map-home-x map-home-y))
             (define safe-lull?
               (or (fl< ven 75.0) ; physics: <75.0e zero castable offensive spells
                   (and (fl< ven 110.0) (not (fp-active-enemy-combat-within? fp vx vy 16.0))) ; physics: 16.0t non-combat lull
                   (not (fp-active-enemy-combat-within? fp vx vy 20.0)))) ; physics: 20.0t safe-home recharge
             (define on-bldg
               (and safe-lull?
                    (fairplay-tactical-budget-camera-fixated? budget)
                    (< (onscreen-batches-used) (fairplay-tactical-budget-max-onscreen-batches budget))
                    (point-in-budget-viewport? budget vx vy)
                    (not (fp-active-enemy-combat-within? fp vx vy 10.0))
                    (for/fold ([bb #f] [bs -1.0e9] #:result bb) ([be (in-list safe-consume-bldgs)])
                      (define bh (first be)) (define bx (second be)) (define by (third be)) (define bsc0 (fourth be))
                      (define btag (uh-tag bh))
                      (define ccnt (spell-unit-claim-count det-claims 'viper-consume btag frame))
                      (if (and (point-in-budget-viewport? budget bx by)
                               (< ccnt (zerg-healthy-consume-bldg-max-casters bh)))
                          (let ([sc (fl- bsc0 (fl+ (fl* 2.0 (dist2d vx vy bx by)) (fl* 35.0 (exact->inexact ccnt))))])
                            (if (fl> sc bs) (values bh sc) (values bb bs)))
                          (values bb bs)))))
             (cond
               [on-bldg
                (define btag (uh-tag on-bldg))
                (spell-claim-unit?! det-claims 'viper-consume btag frame 45
                                    #:caster-tag vid #:max-casters (zerg-healthy-consume-bldg-max-casters on-bldg))
                (when already-acted (hash-set! already-acted vid #t))
                (set! out
                      (cons (tactical-command-batch 'detectors-support 'single-caster #t
                                                    'cast-unit 'viper-consume
                                                    (list vid) btag #f #f #f)
                            out))]
               [(> rem-off-det 0)
                (define best-b
                  (argmax (lambda (be) (fl- (fourth be) (fl* 2.0 (dist2d vx vy (second be) (third be)))))
                          safe-consume-bldgs))
                (define bx (second best-b))
                (define by (third best-b))
                (define qbx (quantize-minimap bx))
                (define qby (quantize-minimap by))
                (define act-mv (resolve-unit-active-move-target vu fp oledger))
                (define already-en-route?
                  (and act-mv (fl<= (dist2d (car act-mv) (cdr act-mv) qbx qby) 4.0))) ; physics: 4.0t minimap-quantized target match
                (when (and (fl> (dist2d vx vy bx by) 5.5) ; physics: <=5.5t sits inside SC2 6.0t Viper Consume cast range
                           (not already-en-route?))
                  (set! rem-off-det (- rem-off-det 1))
                  (set! out
                        (cons (tactical-command-batch 'detectors-support 'control-group #f
                                                      'batch-move 'move
                                                      (list vid) 0 qbx qby #f)
                              out)))])))))

     ;; 1a. Fragile Flyer <=11.0t Enemy AA / Recent-HP-Loss Retreat Reflex (Observer/Overseer/Raven)
     (define retreating-flyer-pts '())
     (define retreating-set (make-hasheqv))
     ;; A shared retreat averages destinations. Only shorten a single
     ;; on-screen detector's escape where the precise point can be issued.
     (define flyers (append raven-tags mobile-det-tags))
     (define escort-budget
       (and (= (length flyers) 1)
            (fairplay-tactical-budget-camera-fixated? budget)
            (< (onscreen-batches-used) (fairplay-tactical-budget-max-onscreen-batches budget))
            budget))
     (for ([t (in-list flyers)])
       (define u (fp-ally-unit-by-tag fp t))
       (define rpt
         (and u (fragile-flyer-aa-retreat-target st fp u map-nat-x map-nat-y frame
                                                  #:parent-view parent-view #:escort-budget escort-budget)))
       (when rpt
         (hash-set! retreating-set t #t)
         (set! retreating-flyer-pts (cons (list t (car rpt) (cdr rpt)) retreating-flyer-pts))))
     (when (pair? retreating-flyer-pts)
       (define rtags (map first (reverse retreating-flyer-pts)))
       (define rn (exact->inexact (length retreating-flyer-pts)))
       (define rx (fl/ (for/fold ([s 0.0]) ([p (in-list retreating-flyer-pts)]) (fl+ s (second p))) rn))
       (define ry (fl/ (for/fold ([s 0.0]) ([p (in-list retreating-flyer-pts)]) (fl+ s (third p))) rn))
       (try-emit-det-pos! 'batch-move 'move rtags rx ry
                          #:urgent? #t #:escort-role 'detector-retreat #:is-true-detector? #t)
       (set! raven-tags (filter (lambda (t) (not (hash-has-key? retreating-set t))) raven-tags))
       (set! mobile-det-tags (filter (lambda (t) (not (hash-has-key? retreating-set t))) mobile-det-tags)))

     ;; 1b-ms. 90s Remembered-Stealth Overseer/Observer Army Escort & Multi-Base Observer Split
     ;;        (`plan-mobile-detector-cloak-and-home-escort` from `mode-and-stealth-safety.rkt`)
     (when (and (or (pair? mobile-det-tags) (pair? raven-tags))
                (or enemy-cloak-or-burrow-risk?
                    (and (>= (length mobile-det-tags) 2) ; pro-data: >=2 mobile detectors unlocks multi-base split
                         (>= (length ally-ths-det) 3) ; pro-data: >=3 TownHalls required for multi-base split
                         (>= (- frame (hash-ref (squad-ability-state-mode-last-frame-ht st) 'ms-split-eval-f -9999)) 16)) ; pro-data: 16f peaceful multi-base split cadence
                    (and (not parent-view)
                         (hash-has-key? (squad-ability-state-leapfrog-ht st) 'mode-stealth-state))))
       (hash-set! (squad-ability-state-mode-last-frame-ht st) 'ms-split-eval-f frame)
       (define (ensure-ms-id u)
         (if (and (hash? u) (not (hash-has-key? u 'id)))
             (hash-set u 'id (uh-tag u))
             u))
       (define ag-ms (frame-perception-ally-all-grid fp))
       (define av-ms (spatial-grid-entries ag-ms))
       (define eg-ms (frame-perception-enemy-all-grid fp))
       (define ev-ms (spatial-grid-entries eg-ms))
       (define-values (ms-ally-units ms-ally-bldgs ms-combat-units)
         (for/fold ([au-acc '()] [ab-acc '()] [cu-acc '()])
                   ([i (in-range (spatial-grid-count ag-ms))])
           (define ae (vector-ref av-ms i))
           (define asym (fp-entry-sym ae))
           (cond
             [(memq asym '(creep-tumor creep-tumor-burrowed creep-tumor-queen larva egg drone probe scv mule))
              (values au-acc ab-acc cu-acc)]
             [else
              (define u (ensure-ms-id (fp-entry-unit ae)))
              (cond
                [(not (hash? u)) (values au-acc ab-acc cu-acc)]
                [(fp-entry-bldg? ae) (values au-acc (cons u ab-acc) cu-acc)]
                [(fp-entry-combat? ae) (values (cons u au-acc) ab-acc (cons u cu-acc))]
                [else (values (cons u au-acc) ab-acc cu-acc)])])))
       (define-values (ms-enemy-units ms-enemy-bldgs)
         (for/fold ([eu-acc '()] [eb-acc '()])
                   ([i (in-range (spatial-grid-count eg-ms))])
           (define ee (vector-ref ev-ms i))
           (define eu (ensure-ms-id (fp-entry-unit ee)))
           (cond
             [(not (hash? eu)) (values eu-acc eb-acc)]
             [(fp-entry-bldg? ee) (values eu-acc (cons eu eb-acc))]
             [else (values (cons eu eu-acc) eb-acc)])))
       (define avail-det-set (list->seteqv (append mobile-det-tags raven-tags)))
       (define already-claimed-ms
         (for/fold ([s (seteqv)]) ([de (in-list (frame-perception-ally-detectors fp))])
           (define du (if (fp-entry? de) (fp-entry-unit de) de))
           (define did (if (hash? du) (uh-tag du) 0))
           (if (and (> did 0) (not (set-member? avail-det-set did)))
               (set-add s did)
               s)))
       (define escort-atk-pt
         (if parent-view
             (cons (squad-view-centroid-x parent-view) (squad-view-centroid-y parent-view))
             (cons map-enemy-x map-enemy-y)))
       (define-values (ms-cmds ms-claimed-ids _ms-escorted-ids)
         (plan-mobile-detector-cloak-and-home-escort
          #:perception fp
          #:stealth-state (squad-ability-mode-stealth-state st)
          #:ally-units ms-ally-units
          #:ally-buildings ms-ally-bldgs
          #:combat-units ms-combat-units
          #:enemy-units ms-enemy-units
          #:enemy-buildings ms-enemy-bldgs
          #:base-x map-home-x
          #:base-y map-home-y
          #:enemy-x map-enemy-x
          #:enemy-y map-enemy-y
          #:frame frame
          #:enemy-race (or (and (hash? nav-meta) (hash-ref nav-meta 'enemy-race #f)) 'Unknown)
          #:requires-detection? enemy-cloak-or-burrow-risk?
          #:attack-target-xy escort-atk-pt
          #:already-claimed-ids already-claimed-ms))
       (define multi-base-split-eligible?
         (and (>= (length ally-ths-det) 3) ; pro-data: >=3 allied TownHalls unlocks secondary Observer base split
              (null? (frame-perception-enemy-cloaked-or-burrowed fp))))
       (for ([mc (in-list ms-cmds)])
         (when (pair? mc)
           (cond
             [(and (eq? (car mc) 'move) (= (length mc) 4))
              (define did (second mc))
              (define mtx (clamp-playable-xy (to-fl (third mc) map-home-x)))
              (define mty (clamp-playable-xy (to-fl (fourth mc) map-home-y)))
              (define parent-near-aa-or-mine?
                (and parent-view
                     (fp-grid-ormap-within
                      (frame-perception-enemy-all-grid fp)
                      (squad-view-centroid-x parent-view)
                      (squad-view-centroid-y parent-view)
                      22.0 ; physics: 22.0t active AA / Widow Mine escort clamp perimeter
                      (lambda (ee _d2)
                        (or (fp-entry-anti-air? ee)
                            (memq (fp-entry-sym ee) '(widow-mine widow-mine-burrowed))))
                      #:include-bldgs? #t)))
              (define dest-near-aa-or-mine?
                (fp-grid-ormap-within
                 (frame-perception-enemy-all-grid fp)
                 mtx mty 18.0 ; physics: 18.0t destination AA / Widow Mine safety margin
                 (lambda (ee _d2)
                   (or (fp-entry-anti-air? ee)
                       (memq (fp-entry-sym ee) '(widow-mine widow-mine-burrowed))))
                 #:include-bldgs? #t))
              (define secondary-base-split?
                (and parent-view
                     multi-base-split-eligible?
                     (not parent-near-aa-or-mine?)
                     (not dest-near-aa-or-mine?)
                     (> (length mobile-det-tags) 1) ; governor-param: keep >=1 primary army detector for 1b escort
                     (fl> (dist2d mtx mty
                                  (squad-view-centroid-x parent-view)
                                  (squad-view-centroid-y parent-view))
                          12.0))) ; physics: >12.0t home/expansion Nexus mineral-line split
              ;; Primary army detector stays owned by 1b's <=front_ally+0.5t & AA-rear-pocket clamp whenever parent-view exists!
              (define allow-ms-move?
                (or (not parent-view)
                    secondary-base-split?))
              (when (and allow-ms-move?
                         (exact-positive-integer? did)
                         (set-member? avail-det-set did)
                         (or (memv did mobile-det-tags) (memv did raven-tags)))
                (define du (fp-ally-unit-by-tag fp did))
                (when (and du
                           (let-values ([(ux uy) (uh-xy du map-home-x map-home-y)])
                             (fl>= (dist2d ux uy mtx mty) DETECTOR-LEASH-DEADBAND-TILES)))
                  (define ref-cx (if parent-view (squad-view-centroid-x parent-view) map-home-x))
                  (define ref-cy (if parent-view (squad-view-centroid-y parent-view) map-home-y))
                  (try-emit-det-pos! 'batch-move 'move (list did) mtx mty
                                     #:pcx ref-cx #:pcy ref-cy
                                     #:escort-role 'detector-stealth-90s
                                     #:is-true-detector? #t))
                (set! mobile-det-tags (remove did mobile-det-tags =))
                (set! raven-tags (remove did raven-tags =)))]
             [(and (eq? (car mc) 'cast-spell)
                   (= (length mc) 3)
                   (memq (third mc) '(morph-observer-mode morph-overseer-mode observer-mode overseer-mode)))
              (define did (second mc))
              (define ab-sym (third mc))
              (define du (and (exact-positive-integer? did) (fp-ally-unit-by-tag fp did)))
              (when (and du
                         (memv did mobile-det-tags)
                         (fairplay-tactical-budget-camera-fixated? budget)
                         (< (onscreen-batches-used) (fairplay-tactical-budget-max-onscreen-batches budget))
                         (let-values ([(ux uy) (uh-xy du map-home-x map-home-y)])
                           (point-in-budget-viewport? budget ux uy)))
                (set! out
                      (cons (tactical-command-batch 'detectors-support 'single-caster #t
                                                    'batch-ability-no-target ab-sym
                                                    (list did) 0 #f #f #f)
                            out))
                (set! mobile-det-tags (remove did mobile-det-tags =)))]
             [else (void)])))
       ;; Remove secondary detectors already anchored over home/expansion bases within leash deadband
       ;; while preserving >= 1 primary army detector for 1b's <=front_ally+0.5t & AA-rear-pocket escort!
       (for ([cid (in-list ms-claimed-ids)])
         (when (and (exact-positive-integer? cid)
                    (or (not parent-view)
                        (and multi-base-split-eligible?
                             (> (length mobile-det-tags) 1)))) ; governor-param: preserve >=1 primary army detector for 1b
           (set! mobile-det-tags (remove cid mobile-det-tags =))
           (set! raven-tags (remove cid raven-tags =)))))

     ;; 1b0. Home-Defense Undetected Stealth Escort (0 local static detection)
     (when (and home-undetected-stealth-xy
                (or (pair? mobile-det-tags) (pair? raven-tags)))
       (define hsx (car home-undetected-stealth-xy))
       (define hsy (cdr home-undetected-stealth-xy))
       (define hcx (if home-sv (squad-view-centroid-x home-sv) map-home-x))
       (define hcy (if home-sv (squad-view-centroid-y home-sv) map-home-y))
       (define main-near-stealth?
         (and main-sv
              (for/or ([ce (in-list (frame-perception-enemy-cloaked-or-burrowed fp))])
                (define cx0 (if (fp-entry? ce) (fp-entry-x ce) (to-fl (hash-ref ce 'x 0.0) 0.0)))
                (define cy0 (if (fp-entry? ce) (fp-entry-y ce) (to-fl (hash-ref ce 'y 0.0) 0.0)))
                (fl< (dist2d (squad-view-centroid-x main-sv) (squad-view-centroid-y main-sv) cx0 cy0) 18.0)))) ; physics: 18.0t main-army stealth contact
       (define cand-pool (if (pair? mobile-det-tags) mobile-det-tags raven-tags))
       (define best-hdet
         (argmin (lambda (t)
                   (define u (fp-ally-unit-by-tag fp t))
                   (if u (let-values ([(ux uy) (uh-xy u hcx hcy)]) (dist2d ux uy hsx hsy)) 1e9))
                 cand-pool))
       (define closer-to-home?
         (or (not main-sv)
             (let ([u (fp-ally-unit-by-tag fp best-hdet)])
               (and u (let-values ([(ux uy) (uh-xy u hcx hcy)])
                        (fl<= (dist2d ux uy hsx hsy)
                              (dist2d ux uy (squad-view-centroid-x main-sv) (squad-view-centroid-y main-sv))))))))
       (when (or (not main-sv)
                 (>= (+ (length mobile-det-tags) (length raven-tags)) 2) ; governor-param: peel 1 of >=2 detectors to home
                 (not main-near-stealth?)
                 closer-to-home?)
         (define hdx (fl- hsx hcx))
         (define hdy (fl- hsy hcy))
         (define hd (flmax 1.0 (flsqrt (fl+ (fl* hdx hdx) (fl* hdy hdy)))))
         (define hux (fl/ hdx hd))
         (define huy (fl/ hdy hd))
         (define hstep (flmax (fl- 0.0 DETECTOR-ESCORT-REAR-TILES) (fl- hd DETECTOR-STEALTH-STEP-TILES)))
         (define htx (clamp-playable-xy (fl+ hcx (fl* hstep hux))))
         (define hty (clamp-playable-xy (fl+ hcy (fl* hstep huy))))
         (define hu (fp-ally-unit-by-tag fp best-hdet))
         (when (and hu (let-values ([(ux uy) (uh-xy hu hcx hcy)])
                         (fl>= (dist2d ux uy htx hty) DETECTOR-LEASH-DEADBAND-TILES)))
           (try-emit-det-pos! 'batch-move 'move (list best-hdet) htx hty
                              #:pcx hcx #:pcy hcy #:ux0 hux #:uy0 huy
                              #:escort-role 'detector-home #:is-true-detector? #t))
         (set! mobile-det-tags (remove best-hdet mobile-det-tags =))
         (set! raven-tags (remove best-hdet raven-tags =))))

     ;; 1a2. W45-T3 Cliff-Standoff Flyer Spotter: step 1 safe air spotter to 10.5t sight edge
     ;;      (outside 7.75t MissileTurret) to reveal fogged high-ground SiegeTankSieged/Lurkers for Liberators/Tanks!
     (when (and parent-view
                (not (eq? (squad-view-state parent-view) 'retreat))
                (or (pair? raven-tags) (pair? unacted-medivac-tags) (pair? mobile-det-tags)))
       (define pcx0 (squad-view-centroid-x parent-view))
       (define pcy0 (squad-view-centroid-y parent-view))
       (define fog-cliff-pt
         (for/fold ([best #f] [bd 18.0] #:result best)
                   ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) pcx0 pcy0 18.0))])
           (define eu (fp-entry-unit ee))
           (if (and (memq (fp-entry-sym ee) '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed))
                    (not (enemy-hash-live-visible? eu))
                    (fp-grid-ormap-within (frame-perception-ally-all-grid fp) (fp-entry-x ee) (fp-entry-y ee) 14.5
                                          (lambda (ae _d2) (memq (fp-entry-sym ae) '(liberator liberator-ag siege-tank-sieged)))
                                          #:include-bldgs? #f))
               (let ([d0 (dist2d pcx0 pcy0 (fp-entry-x ee) (fp-entry-y ee))])
                 (if (fl< d0 bd) (values (cons (fp-entry-x ee) (fp-entry-y ee)) d0) (values best bd)))
               (values best bd))))
       (when fog-cliff-pt
         (define sx (car fog-cliff-pt))
         (define sy (cdr fog-cliff-pt))
         (define sdx (fl- sx pcx0))
         (define sdy (fl- sy pcy0))
         (define sd (flmax 1.0 (flsqrt (fl+ (fl* sdx sdx) (fl* sdy sdy)))))
         (define sux (fl/ sdx sd))
         (define suy (fl/ sdy sd))
         (define spot-x (clamp-playable-xy (fl- sx (fl* 10.2 sux)))) ; physics: 10.2t inside 11.0t air sight, outside 7.75t Turret
         (define spot-y (clamp-playable-xy (fl- sy (fl* 10.2 suy))))
         (when (not (fp-enemy-aa-within? fp spot-x spot-y 9.0)) ; physics: 9.0t AA-safe spotter edge
           (define spot-tag
             (cond [(pair? raven-tags) (car raven-tags)]
                   [(pair? unacted-medivac-tags) (car unacted-medivac-tags)]
                   [else (car mobile-det-tags)]))
           (define su (fp-ally-unit-by-tag fp spot-tag))
           (when (and su (let-values ([(ux uy) (uh-xy su pcx0 pcy0)])
                           (fl>= (dist2d ux uy spot-x spot-y) DETECTOR-LEASH-DEADBAND-TILES)))
             (try-emit-det-pos! 'batch-move 'move (list spot-tag) spot-x spot-y
                                #:pcx pcx0 #:pcy pcy0 #:ux0 sux #:uy0 suy
                                #:escort-role 'cliff-spotter #:is-true-detector? (not (not (memv spot-tag (append raven-tags mobile-det-tags)))))
             (set! raven-tags (remove spot-tag raven-tags =))
             (set! unacted-medivac-tags (remove spot-tag unacted-medivac-tags =))
             (set! mobile-det-tags (remove spot-tag mobile-det-tags =))))))

     ;; 1b. Parent-Squad Escort: Medivac Scan-Move (19), Raven `-2.0t` Standby & Clamped `near-stealth` Detector
     (when (and parent-view
                (or (pair? unacted-medivac-tags)
                    (pair? unacted-prism-tags)
                    (pair? raven-tags)
                    (pair? mobile-det-tags)))
       (define pcx (squad-view-centroid-x parent-view))
       (define pcy (squad-view-centroid-y parent-view))
       (define near-stealth
         (let ([cs (frame-perception-enemy-cloaked-or-burrowed fp)])
           (for/fold ([best #f] [bd 18.0] #:result best) ([ce (in-list cs)])
             (define cx0 (if (fp-entry? ce) (fp-entry-x ce) (to-fl (hash-ref ce 'x pcx) pcx)))
             (define cy0 (if (fp-entry? ce) (fp-entry-y ce) (to-fl (hash-ref ce 'y pcy) pcy)))
             (define d0 (dist2d pcx pcy cx0 cy0))
             (if (fl< d0 bd) (values (cons cx0 cy0) d0) (values best bd)))))
       (define near-e (fp-grid-nearest (frame-perception-enemy-all-grid fp) pcx pcy 22.0)) ; physics: 22.0t tactical contact horizon
       (define ex (if near-stealth (car near-stealth) (if near-e (fp-entry-x near-e) map-enemy-x)))
       (define ey (if near-stealth (cdr near-stealth) (if near-e (fp-entry-y near-e) map-enemy-y)))
       (define dx (fl- ex pcx))
       (define dy (fl- ey pcy))
       (define d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
       (define ux0 (fl/ dx d))
       (define uy0 (fl/ dy d))
       (define-values (fcx fcy front-ally-proj)
         (parent-front-ground-cluster fp parent-view pcx pcy ux0 uy0))
       (define etx (clamp-playable-xy (fl- fcx (fl* MEDIVAC-ESCORT-REAR-TILES ux0))))
       (define ety (clamp-playable-xy (fl- fcy (fl* MEDIVAC-ESCORT-REAR-TILES uy0))))
       (define (escort-medivacs!)
         (when (pair? unacted-medivac-tags)
           (define lag-meds
             (filter (lambda (t)
                       (define u (fp-ally-unit-by-tag fp t))
                       (and u (let-values ([(ux uy) (uh-xy u fcx fcy)])
                                (or (fl>= (dist2d ux uy etx ety) DETECTOR-LEASH-DEADBAND-TILES)
                                    (fl> (fl+ (fl* (fl- ux fcx) ux0) (fl* (fl- uy fcy) uy0)) 0.5))))) ; physics: pull back Medivac >0.5t ahead of bio
                     (reverse unacted-medivac-tags)))
           (try-emit-det-pos! 'batch-attack-pos 'scan-move lag-meds etx ety
                              #:pcx pcx #:pcy pcy #:escort-role 'transport-medivac)))
       (define (escort-prisms!)
         (when (pair? unacted-prism-tags)
           (define lag-prisms
             (filter (lambda (t)
                       (define u (fp-ally-unit-by-tag fp t))
                       (and u (let-values ([(ux uy) (uh-xy u fcx fcy)])
                                (fl>= (dist2d ux uy etx ety) DETECTOR-LEASH-DEADBAND-TILES))))
                     (reverse unacted-prism-tags)))
           (try-emit-det-pos! 'batch-move 'move lag-prisms etx ety
                              #:pcx pcx #:pcy pcy #:escort-role 'transport-prism)))
       (define (escort-mobile-dets-and-ravens!)
         ;; W57-P1-4: Partition army-escort Observers separately so they hold 3.0..5.0t behind main-army centroid
         ;; away from enemy AA (Viking/Cyclone/Turret/WidowMine) while 11.0t detector radius covers the frontline!
         (when (pair? mobile-det-tags)
           (define-values (obs-det-tags other-det-tags)
             (partition (lambda (t)
                          (define u (fp-ally-unit-by-tag fp t))
                          (and u (memq (uh-sym u) '(observer observer-siege-mode))))
                        mobile-det-tags))
           (when (pair? obs-det-tags)
             (define near-obs-aa
               (for/fold ([best #f] [bd 18.0] #:result best) ; physics: 18.0t enemy AA scan around main-army centroid
                         ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) pcx pcy 18.0))])
                 (define es (fp-entry-sym ee))
                 (if (or (memq es OBSERVER-AA-THREAT-SYMS)
                         (hash-has-key? ENEMY-AA-THREAT-SYMS es))
                     (let ([d0 (dist2d pcx pcy (fp-entry-x ee) (fp-entry-y ee))])
                       (if (fl< d0 bd) (values ee d0) (values best bd)))
                     (values best bd))))
             (define-values (obs-ux obs-uy)
               (if near-obs-aa
                   (let* ([adx (fl- (fp-entry-x near-obs-aa) pcx)]
                          [ady (fl- (fp-entry-y near-obs-aa) pcy)]
                          [ad (flmax 1.0 (flsqrt (fl+ (fl* adx adx) (fl* ady ady))))])
                     (values (fl/ adx ad) (fl/ ady ad)))
                   (values ux0 uy0)))
             (define obs-rear-d
               (if near-obs-aa OBSERVER-ESCORT-AA-REAR-TILES OBSERVER-ESCORT-REAR-TILES))
             (define otx (clamp-playable-xy (fl- pcx (fl* obs-rear-d obs-ux))))
             (define oty (clamp-playable-xy (fl- pcy (fl* obs-rear-d obs-uy))))
             (define lagging-obs-tags
               (filter (lambda (t)
                         (define u (fp-ally-unit-by-tag fp t))
                         (and u
                              (let-values ([(ux uy) (uh-xy u pcx pcy)])
                                (define obs-proj (fl+ (fl* (fl- ux pcx) obs-ux) (fl* (fl- uy pcy) obs-uy)))
                                (or (fl>= (dist2d ux uy otx oty) DETECTOR-LEASH-DEADBAND-TILES)
                                    (and near-obs-aa
                                         (fl> obs-proj -3.0)))))) ; physics: pull Observer drifting ahead of -3.0t rear pocket away from AA
                       (reverse obs-det-tags)))
             (try-emit-det-pos! 'batch-move 'move lagging-obs-tags otx oty
                                #:max-proj (and near-obs-aa -3.0) ; physics: keep Observer >=3.0t behind centroid when AA present
                                #:pcx pcx #:pcy pcy #:ux0 obs-ux #:uy0 obs-uy
                                #:escort-role 'detector #:is-true-detector? #t))
           ;; Clamp near-stealth Overseer/other detector target so it NEVER exceeds front_ally_proj + 0.5t
           (when (pair? other-det-tags)
             (define max-det-proj
               (if (and near-stealth (fp-enemy-aa-within? fp (car near-stealth) (cdr near-stealth) 12.0))
                   front-ally-proj ; physics: never lead ahead of front allies when AA covers stealth threat
                   (fl+ front-ally-proj DETECTOR-STEALTH-FRONT-CLAMP-TILES)))
             (define det-step
               (if (and near-stealth (not (eq? (squad-view-state parent-view) 'retreat)))
                   (flmin (fl- d DETECTOR-STEALTH-STEP-TILES) max-det-proj)
                   (fl- 0.0 DETECTOR-ESCORT-REAR-TILES)))
             (define tx (clamp-playable-xy (fl+ pcx (fl* det-step ux0))))
             (define ty (clamp-playable-xy (fl+ pcy (fl* det-step uy0))))
             (define lagging-det-tags
               (filter (lambda (t)
                         (define u (fp-ally-unit-by-tag fp t))
                         (and u
                              (let-values ([(ux uy) (uh-xy u pcx pcy)])
                                (or (fl>= (dist2d ux uy tx ty) DETECTOR-LEASH-DEADBAND-TILES)
                                    (and near-stealth
                                         (fl> (fl+ (fl* (fl- ux pcx) ux0) (fl* (fl- uy pcy) uy0))
                                              (fl+ max-det-proj 0.1))))))) ; physics: pull back detector ahead of front_ally + 0.5t
                       (reverse other-det-tags)))
             (try-emit-det-pos! 'batch-move 'move lagging-det-tags tx ty
                                #:max-proj (and near-stealth max-det-proj)
                                #:pcx pcx #:pcy pcy #:ux0 ux0 #:uy0 uy0
                                #:escort-role 'detector #:is-true-detector? #t)))
         ;; W68-P0-3: Unified CG 3 rear-of-centroid Raven standoff (3.5..5.0t behind frontline centroid
         ;; directly away from nearest enemy combat threat; replaces suicidal 1.5t forward vanguard leash!).
         ;; Ready >=75e Ravens in commit anchor 4.0t behind centroid; cast-spent (<75e) or non-commit Ravens
         ;; anchor 5.0t behind centroid.
         (when (pair? raven-tags)
           (define mode-ht-rv (squad-ability-state-mode-last-frame-ht st))
           (define commit-state? (eq? (squad-view-state parent-view) 'commit))
           (define-values (ready-rv-tags spent-rv-tags)
             (for/fold ([r-acc '()] [s-acc '()] #:result (values (reverse r-acc) (reverse s-acc)))
                       ([t (in-list (reverse raven-tags))])
               (define ru (fp-ally-unit-by-tag fp t))
               (cond
                 [(or (not ru)
                      (unit-active-channel-or-approach-cast? ru oledger mode-ht-rv frame)
                      (for/or ([aid (in-list (extract-unit-order-ability-ids ru))])
                        (memv aid '(259 3747 3753)))) ; physics: SC2 259 AutoTurret / 3747 Matrix / 3753 AAM
                  (values r-acc s-acc)]
                 [(and commit-state?
                       (fl>= (to-fl (hash-ref ru 'energy 0.0) 0.0) 50.0)) ; sc2-constant: >=50.0e Raven holds Interference Matrix / AAM charge
                  (values (cons t r-acc) s-acc)]
                 [else
                  (values r-acc (cons t s-acc))])))
           (define (emit-raven-rear-standoff! tags standoff-d max-proj-d)
             (when (pair? tags)
               (define-values (rtx rty rv-ux rv-uy _fcx _fcy)
                 (compute-squad-caster-rear-standoff-anchor fp pcx pcy ex ey
                                                            #:standoff-tiles standoff-d))
               (define aa-near-rv?
                 (fp-enemy-aa-within? fp pcx pcy 18.0)) ; physics: 18.0t enemy AA threat horizon for flying Raven
               (define lag-ravens
                 (filter (lambda (t)
                           (define u (fp-ally-unit-by-tag fp t))
                           (and u
                                (let-values ([(ux uy) (uh-xy u pcx pcy)])
                                  (define u-proj (fl+ (fl* (fl- ux pcx) rv-ux) (fl* (fl- uy pcy) rv-uy)))
                                  (define d-r (dist2d ux uy rtx rty))
                                  (if (and (not aa-near-rv?)
                                           (not commit-state?)
                                           (fl<= u-proj 0.5) ; physics: at/behind army centroid with zero AA during non-commit staging
                                           (fl< d-r 5.5)) ; physics: skip tiny <5.5t staging nudge that burns burst APM ahead of Scans
                                      #f
                                      (or (fl>= d-r DETECTOR-LEASH-DEADBAND-TILES)
                                          (fl> u-proj max-proj-d)))))) ; physics: pull back any Raven drifting ahead of rear standoff band
                         tags))
               (try-emit-det-pos! 'batch-move 'move lag-ravens rtx rty
                                  #:max-proj max-proj-d
                                  #:pcx pcx #:pcy pcy #:ux0 rv-ux #:uy0 rv-uy
                                  #:escort-role 'raven #:is-true-detector? #t)))
           (define air-vanguard-escort?
             (and commit-state?
                  (>= (for/sum ([ptag (in-list (squad-view-unit-tags parent-view))])
                        (define pu (fp-ally-unit-by-tag fp ptag))
                        (case (and pu (uh-sym pu))
                          [(battlecruiser) 6] ; sc2-constant: 6-supply Battlecruiser air vanguard
                          [(viking viking-fighter) 2] ; sc2-constant: 2-supply Viking air vanguard
                          [else 0]))
                      12) ; pro-data: >= 12 Viking/BC air-vanguard supply shields ready >=75e Raven
                  (for/or ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) pcx pcy 20.0))])
                    (memq (fp-entry-sym ee) '(tempest carrier battlecruiser mothership))))) ; physics: <= 20.0t capital air battle
           (define ready-rv-standoff
             (if air-vanguard-escort?
                 0.8 ; physics: 0.8t behind Viking/BC air-vanguard centroid (~2.0t behind front BC) keeps Raven inside 9.0t Matrix range
                 RAVEN-STANDBY-REAR-TILES))
           (define ready-rv-max-proj
             (if air-vanguard-escort?
                 0.0 ; physics: keep AA-escorted air-vanguard Raven at/behind Viking/BC centroid (<= 0.0t)
                 (fl- 0.0 CASTER-REAR-STANDOFF-MIN-TILES)))
           (emit-raven-rear-standoff! ready-rv-tags ready-rv-standoff ready-rv-max-proj)
           (emit-raven-rear-standoff! spent-rv-tags RAVEN-SPENT-REAR-TILES -4.5)))
       (if enemy-cloak-or-burrow-risk?
           (begin (escort-mobile-dets-and-ravens!)
                  (escort-medivacs!)
                  (escort-prisms!))
           (begin (escort-medivacs!)
                  (escort-mobile-dets-and-ravens!)
                  (escort-prisms!))))

     ;; 2. Zerg Overlord Anti-Air Flee & Action-Modality Vision Network
     ;;    `MOVE (16)` is `'minimap-coarse`: only the selected Overlord `oid` needs ownership/selection,
     ;;    NEVER the 120-tile cross-map pillar destination!
     (define has-det-move-already?
       (for/or ([b (in-list out)])
         (eq? (tactical-command-batch-kind b) 'batch-move)))
     (when (and (pair? overlord-units)
                (not has-det-move-already?)
                (or (and (fairplay-tactical-budget-camera-fixated? budget)
                         (> (fairplay-tactical-budget-max-onscreen-batches budget) (onscreen-batches-used)))
                    (> rem-off-det 0)))
       (define cg-map (fairplay-tactical-budget-assigned-control-groups budget))
       (define det-cg-bound?
         (and (hash? cg-map)
              (hash-has-key? cg-map 'detectors-support)
              (> (fairplay-tactical-budget-max-offscreen-batches budget) 0)))
       (define (overlord-selectable? u)
         (or det-cg-bound?
             (and (fairplay-tactical-budget-camera-fixated? budget)
                  (> (fairplay-tactical-budget-max-onscreen-batches budget) (length out))
                  (let-values ([(ux uy) (uh-xy u map-home-x map-home-y)])
                    (point-in-budget-viewport? budget ux uy)))))
       (define (overlord-already-moving-to? u tx ty)
         (define tgt (resolve-unit-active-move-target u fp oledger))
         (and tgt
              (fl< (dist2d (car tgt) (cdr tgt) tx ty) OVERLORD-ARRIVAL-DEADBAND-TILES)))
       (define selectable-ovs (filter overlord-selectable? overlord-units))
       (define size (current-tactical-map-size))
       (define saw-aa? #f)
       (define (overlord-escape u ux uy threats)
         (define (distance2 e)
           (define dx (fl- ux (fp-entry-x e)))
           (define dy (fl- uy (fp-entry-y e)))
           (fl+ (fl* dx dx) (fl* dy dy)))
         (define nearest (argmin distance2 threats))
         (define clearance (distance2 nearest))
         ;; Leave room for minimap rounding inside the wire's playable inset.
         (define xmax (fl- (car size) 4.0))
         (define ymax (fl- (cdr size) 4.0))
         (define direct
           (overlord-flee-waypoint ux uy (cons (fp-entry-x nearest) (fp-entry-y nearest))
                                   map-nat-x map-nat-y xmax ymax))
         (define x-wall? (or (fl= (car direct) 4.0) (fl= (car direct) xmax)))
         (define y-wall? (or (fl= (cdr direct) 4.0) (fl= (cdr direct) ymax)))
         ;; A projected retreat can point back into fire. Check the actual
         ;; click path, including AA just beyond the immediate alarm radius.
         (define nearby
           (if (or x-wall? y-wall?)
               (filter overlord-aa-entry?
                       (fp-grid-query-radius enemy-grid ux uy (fl* 2.0 OVERLORD-AA-FLEE-RADIUS)))
               '()))
         (define (route x y)
           (define local?
             (and (fairplay-tactical-budget-camera-fixated? budget)
                  (point-in-budget-viewport? budget x y)))
           (define fx (if local? x (quantize-minimap x)))
           (define fy (if local? y (quantize-minimap y)))
           (and (or local? (> (fairplay-tactical-budget-max-offscreen-batches budget) 0))
                (fl>= (dist2d ux uy fx fy) OVERLORD-ARRIVAL-DEADBAND-TILES)
                (for/and ([e (in-list nearby)])
                  (fl>= (point-segment-dist-sq (fp-entry-x e) (fp-entry-y e) ux uy fx fy)
                        clearance))
                (cons fx fy)))
         ;; Head-on pressure can pin the direct click against the wall.
         ;; Try both tangents before giving up this unit's escape.
         (define dest
           (or (route (car direct) (cdr direct))
               (and y-wall?
                    (or (route (clamp-playable-xy (fl+ ux OVERLORD-AA-FLEE-RADIUS) xmax) (cdr direct))
                        (route (clamp-playable-xy (fl- ux OVERLORD-AA-FLEE-RADIUS) xmax) (cdr direct))))
               (and x-wall?
                    (or (route (car direct) (clamp-playable-xy (fl+ uy OVERLORD-AA-FLEE-RADIUS) ymax))
                        (route (car direct) (clamp-playable-xy (fl- uy OVERLORD-AA-FLEE-RADIUS) ymax))))))
         (and dest
              (not (overlord-already-moving-to? u (car dest) (cdr dest)))
              (tactical-command-batch 'detectors-support 'control-group #f
                                      'batch-move 'move (list (uh-tag u)) 0 (car dest) (cdr dest) #f)))
       (define enemy-grid (frame-perception-enemy-all-grid fp))
       ;; A trapped flyer must not take the only escape click from another.
       (define escape
         (for/or ([u (in-list selectable-ovs)])
           (define-values (ux uy) (uh-xy u map-home-x map-home-y))
           (define threats
             (filter overlord-aa-entry?
                     (fp-grid-query-radius enemy-grid ux uy OVERLORD-AA-FLEE-RADIUS)))
           (and (pair? threats)
                (begin (set! saw-aa? #t)
                       (overlord-escape u ux uy threats)))))
       (when (and saw-aa? (hash? eff-scout-state) (not (immutable? eff-scout-state)))
         (hash-set! eff-scout-state 'ov1-peek-aborted? #t)
         (hash-set! eff-scout-state 'enemy-aa-spotted? #t))
       (cond
         [escape (set! out (cons escape out))]
         [saw-aa? (void)]
         [(and (pair? selectable-ovs)
               (>= (- frame (squad-ability-state-overlord-last-frame st))
                   OVERLORD-VISION-CADENCE-FRAMES))
          (define ally-base-pts
            (for/fold ([acc '()]) ([th (in-list (frame-perception-ally-ths fp))])
              (define bh (if (fp-entry? th) (fp-entry-unit th) th))
              (if (hash? bh)
                  (let-values ([(tx0 ty0) (uh-xy bh map-home-x map-home-y)])
                    (cons (cons tx0 ty0) acc))
                  acc)))
          (define all-e-units
            (for/list ([eu (in-list (frame-perception-enemy-combat-units fp))])
              (if (fp-entry? eu) (fp-entry-unit eu) eu)))
          (define eg (frame-perception-enemy-all-grid fp))
          (define ev (spatial-grid-entries eg))
          (define all-e-bldgs
            (for/fold ([acc '()]) ([i (in-range (spatial-grid-count eg))])
              (define ee (vector-ref ev i))
              (if (fp-entry-bldg? ee) (cons (fp-entry-unit ee) acc) acc)))
          (define ov-plan
            (plan-overlord-vision-network
             overlord-units
             #:map-width (car size) #:map-height (cdr size)
             #:frame frame
             #:base-x map-home-x
             #:base-y map-home-y
             #:nat-x map-nat-x
             #:nat-y map-nat-y
             #:enemy-x map-enemy-x
             #:enemy-y map-enemy-y
             #:enemy-nat-x raw-enemy-nat-x
             #:enemy-nat-y raw-enemy-nat-y
             #:enemy-third-x raw-enemy-third-x
             #:enemy-third-y raw-enemy-third-y
             #:enemy-units all-e-units
             #:enemy-buildings all-e-bldgs
             #:ally-bases ally-base-pts
             #:confirmed-enemy-geysers nav-confirmed-geysers
             #:owm-tech-entropy nav-owm-entropy
             #:perception fp
             #:scout-state eff-scout-state))
          (define ov-assigns (overlord-vision-plan-assignments ov-plan))
          ;; Pick first selectable Overlord needing >= 3.0t repositioning (prioritizing aa-retreat first)
          (define sorted-assigns
            (append (filter (lambda (a) (eq? (overlord-vision-assignment-role a) 'aa-retreat)) ov-assigns)
                    (filter (lambda (a) (not (eq? (overlord-vision-assignment-role a) 'aa-retreat))) ov-assigns)))
          (define chosen-ov-cmd
            (for/or ([a (in-list sorted-assigns)])
              (define oid (overlord-vision-assignment-unit-id a))
              (define otx (overlord-vision-assignment-target-x a))
              (define oty (overlord-vision-assignment-target-y a))
              (define u (and (exact-positive-integer? oid)
                             (findf (lambda (ov) (= (uh-tag ov) oid)) selectable-ovs)))
              (and u
                   (overlord-vision-assignment-action-sexp a)
                   (let-values ([(ox oy) (uh-xy u map-home-x map-home-y)])
                     (define dest-onscreen?
                       (and (fairplay-tactical-budget-camera-fixated? budget)
                            (point-in-budget-viewport? budget otx oty)))
                     (define eff-tx (if dest-onscreen? otx (quantize-minimap otx)))
                     (define eff-ty (if dest-onscreen? oty (quantize-minimap oty)))
                     (and (or dest-onscreen? (> (fairplay-tactical-budget-max-offscreen-batches budget) 0))
                          (fl>= (dist2d ox oy eff-tx eff-ty) OVERLORD-ARRIVAL-DEADBAND-TILES)
                          (not (overlord-already-moving-to? u eff-tx eff-ty))
                          (not (and (in-progress-order-ledger? oledger)
                                    (order-ledger-redundant-p2-reissue? oledger oid 'move 0 eff-tx eff-ty frame)))
                          (list oid eff-tx eff-ty))))))
          (set-squad-ability-state-overlord-last-frame! st frame)
          (when chosen-ov-cmd
            (define oid (first chosen-ov-cmd))
            (define eff-tx (second chosen-ov-cmd))
            (define eff-ty (third chosen-ov-cmd))
            (set! out
                  (cons (tactical-command-batch 'detectors-support 'control-group #f
                                                'batch-move 'move
                                                (list oid) 0 eff-tx eff-ty #f)
                        out)))]
         [else (void)]))

     (reverse out)]))
