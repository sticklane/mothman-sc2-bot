#lang racket/base

;; =============================================================================
;; Canonical Wire Schema, Physics Constants & Physical Placement Contract Suite
;; (`tests/wire-schema-contract-test.rkt`)
;; =============================================================================

(require racket/bytes
         racket/list
         racket/math
         racket/port
         racket/set
         "../lib/sc2-game-constants.rkt"
         "../lib/sc2-placement.rkt"
         "../lib/sc2-protobuf-ws.rkt"
         "../lib/fairplay/fairplay-types.rkt")

(define total-checks 0)

(define (assert-true! label cond-val)
  (set! total-checks (add1 total-checks))
  (unless cond-val
    (error 'wire-schema-contract-test "FAILED: ~a" label)))

(define (assert-eq! label actual expected)
  (set! total-checks (add1 total-checks))
  (unless (equal? actual expected)
    (error 'wire-schema-contract-test "FAILED ~a: expected ~s, got ~s" label expected actual)))

(define (assert-approx! label actual expected [eps 1e-3])
  (set! total-checks (add1 total-checks))
  (unless (and (real? actual) (<= (abs (- actual expected)) eps))
    (error 'wire-schema-contract-test "FAILED ~a: expected ~a +/- ~a, got ~s" label expected eps actual)))

(define (pt-dist2d x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

;; -----------------------------------------------------------------------------
;; Protobuf Binary Fixture Helpers (exact s2clientprotocol wire encoding)
;; -----------------------------------------------------------------------------
(define (enc-size2d w h)
  (bytes-append (encode-int32 1 w) (encode-int32 2 h)))

(define (enc-image-data bpp w h raw-bytes)
  (bytes-append (encode-int32 1 bpp)
                (encode-submessage-field 2 (enc-size2d w h))
                (encode-bytes-field 3 raw-bytes)))

(define (enc-unit-order ab-id #:pos [pos #f] #:target-tag [ttag 0] #:progress [prog 0.0])
  (bytes-append
   (encode-uint32 1 ab-id)
   (if pos
       (encode-submessage-field 2 (encode-point3d (car pos) (cdr pos) 8.0))
       #"")
   (if (> ttag 0) (encode-uint64 3 ttag) #"")
   (encode-float32 4 prog)))

(define (enc-rally-target x y [ttag 0])
  (bytes-append
   (encode-submessage-field 1 (encode-point3d x y 8.0))
   (if (> ttag 0) (encode-uint64 2 ttag) #"")))

(define (enc-raw-unit #:display-type [disp 1]
                      #:alliance [ally 1]
                      #:tag tag
                      #:unit-type utype
                      #:owner [owner 1]
                      #:x x
                      #:y y
                      #:z [z 8.0]
                      #:radius [rad 0.5]
                      #:build-progress [bprog 1.0]
                      #:cloak [cloak 3]
                      #:hp [hp 100.0]
                      #:hp-max [hp-max 100.0]
                      #:sh [sh 0.0]
                      #:sh-max [sh-max 0.0]
                      #:en [en 0.0]
                      #:en-max [en-max 0.0]
                      #:minerals [mins 0]
                      #:vespene [vesp 0]
                      #:flying? [fly? #f]
                      #:burrowed? [burr? #f]
                      #:powered? [pow? #t]
                      #:orders [ords '()]
                      #:buffs [buffs '()]
                      #:assigned-harvesters [asgn 0]
                      #:ideal-harvesters [ideal 0]
                      #:weapon-cooldown [wcd 0.0]
                      #:rallies [rallies '()])
  (bytes-append
   (encode-int32 1 disp)
   (encode-int32 2 ally)
   (encode-uint64 3 tag)
   (encode-uint32 4 utype)
   (encode-int32 5 owner)
   (encode-submessage-field 6 (encode-point3d x y z))
   (encode-float32 8 rad)
   (encode-float32 9 bprog)
   (encode-int32 10 cloak)
   (encode-float32 14 hp)
   (encode-float32 15 hp-max)
   (encode-float32 16 sh)
   (encode-float32 36 sh-max)
   (encode-float32 17 en)
   (encode-float32 37 en-max)
   (if (> mins 0) (encode-int32 18 mins) #"")
   (if (> vesp 0) (encode-int32 19 vesp) #"")
   (encode-bool 20 fly?)
   (encode-bool 21 burr?)
   (encode-bool 35 pow?)
   (apply bytes-append (for/list ([o (in-list ords)]) (encode-submessage-field 22 o)))
   (apply bytes-append (for/list ([b (in-list buffs)]) (encode-uint32 27 b)))
   (encode-int32 28 asgn)
   (encode-int32 29 ideal)
   (encode-float32 30 wcd)
   (apply bytes-append (for/list ([rt (in-list rallies)]) (encode-submessage-field 45 rt)))))

(define (enc-power-source x y radius tag)
  (bytes-append
   (encode-submessage-field 1 (encode-point3d x y 8.0))
   (encode-float32 2 radius)
   (encode-uint64 3 tag)))

(define (enc-action-error unit-tag ability-id result-code)
  (bytes-append
   (encode-uint64 1 unit-tag)
   (encode-uint32 2 ability-id)
   (encode-int32 3 result-code)))

(define (enc-player-common #:player-id [pid 1]
                           #:minerals [mins 400]
                           #:vespene [vesp 200]
                           #:food-cap [fcap 46]
                           #:food-used [fused 34]
                           #:food-army [farmy 12]
                           #:food-workers [fwork 22]
                           #:warp-gate-count [wg-cnt 0])
  (bytes-append
   (encode-uint32 1 pid)
   (encode-uint32 2 mins)
   (encode-uint32 3 vesp)
   (encode-uint32 4 fcap)
   (encode-uint32 5 fused)
   (encode-uint32 6 farmy)
   (encode-uint32 7 fwork)
   (encode-uint32 10 wg-cnt)))

(define (make-test-game-info w h)
  (define total-bits (* w h))
  (define nbytes (quotient (+ total-bits 7) 8))
  (define all-ones (make-bytes nbytes #xFF))
  (define flat-h (make-bytes (* w h) 128))
  (define pg (sc2-image-grid 1 w h all-ones #f #f))
  (define thg (sc2-image-grid 8 w h flat-h #f #f))
  (define plg (sc2-image-grid 1 w h all-ones #f #f))
  (sc2-game-info "ContractMap" ""
                 (list (hash 'player-id 1 'race-requested 'Protoss)
                       (hash 'player-id 2 'race-requested 'Terran))
                 (cons w h)
                 (hash 'x0 8 'y0 8 'x1 (- w 8) 'y1 (- h 8))
                 (list (sc2-point2d 32.5 32.5) (sc2-point2d 143.5 143.5))
                 pg thg plg))

(printf "=================================================================\n")
(printf "SUITE: Canonical Wire Schema, Physics & Placement Contract Tests\n")
(printf "=================================================================\n")

;; -----------------------------------------------------------------------------
;; 1. Physics Constants Contract (`sc2-game-constants.rkt`)
;; -----------------------------------------------------------------------------
(printf "[1/6] Verifying Widow Mine DPS & Shimmer DisplayType.Hidden constants...\n")
(let ()
  (define wm-stats (sc2-unit-combat-stats 'widow-mine-burrowed))
  (define tank-stats (sc2-unit-combat-stats 'siege-tank-sieged))
  (assert-approx! "widow-mine-burrowed-ground-dps-4.31"
                  (hash-ref wm-stats 'ground-dps) 4.31 1e-4)
  (assert-approx! "widow-mine-burrowed-air-dps-4.31"
                  (hash-ref wm-stats 'air-dps) 4.31 1e-4)
  (assert-true! "widow-mine-never-outscores-sieged-tank-base-dps"
                (< (hash-ref wm-stats 'ground-dps) (hash-ref tank-stats 'ground-dps)))
  (assert-eq! "shimmer-display-type-hidden-equals-3"
              SC2-SHIMMER-DISPLAY-TYPE-HIDDEN 3))

;; -----------------------------------------------------------------------------
;; 2. Full Binary Protobuf -> `sc2-observation->runtime-obs-hash` Schema Contract
;; -----------------------------------------------------------------------------
(printf "[2/6] Verifying binary ResponseObservation -> runtime obs canonical schema...\n")
(let ()
  (define gw 96)
  (define gh 96)
  (define gi (make-test-game-info gw gh))
  ;; Visibility grid: default 0 (unexplored), (20,20)=1 (fogged), (32,32)=2 (visible)
  (define vis-raw (make-bytes (* gw gh) 0))
  (bytes-set! vis-raw (+ 20 (* 20 gw)) 1)
  (bytes-set! vis-raw (+ 32 (* 32 gw)) 2)
  ;; Creep grid: 1-bpp all 1s
  (define creep-raw (make-bytes (quotient (* gw gh) 8) #xFF))

  (define map-state-bytes
    (bytes-append
     (encode-submessage-field 1 (enc-image-data 8 gw gh vis-raw))
     (encode-submessage-field 2 (enc-image-data 1 gw gh creep-raw))))

  (define player-raw-bytes
    (bytes-append
     (encode-submessage-field 1 (enc-power-source 38.0 34.0 6.5 2002))
     (encode-submessage-field 2 (encode-point3d 32.5 32.5 12.0))))

  (define unit-msgs
    (list
     ;; Main Nexus with 16/16 harvesters, training Probe, and 2 rally_targets (mineral tag + ground point)
     (enc-raw-unit #:tag 2001 #:unit-type 59 #:x 32.5 #:y 32.5 #:radius 2.75
                   #:hp 1000.0 #:hp-max 1000.0 #:sh 1000.0 #:sh-max 1000.0
                   #:en 75.0 #:en-max 200.0
                   #:assigned-harvesters 16 #:ideal-harvesters 16
                   #:orders (list (enc-unit-order 1006 #:progress 0.65))
                   #:rallies (list (enc-rally-target 26.5 32.5 9101)
                                   (enc-rally-target 40.0 36.0 0)))
     ;; Pylon (power source)
     (enc-raw-unit #:tag 2002 #:unit-type 60 #:x 38.0 #:y 34.0 #:radius 1.0
                   #:hp 200.0 #:hp-max 200.0 #:sh 200.0 #:sh-max 200.0)
     ;; Assimilator with 3/3 harvesters
     (enc-raw-unit #:tag 2003 #:unit-type 61 #:x 32.5 #:y 39.5 #:radius 1.5
                   #:hp 450.0 #:hp-max 450.0 #:sh 450.0 #:sh-max 450.0
                   #:vespene 1840 #:assigned-harvesters 3 #:ideal-harvesters 3)
     ;; Probe carrying minerals (buff 271) with shift-queued build order (idx 1)
     (enc-raw-unit #:tag 3001 #:unit-type 84 #:x 30.0 #:y 32.5 #:radius 0.375
                   #:hp 20.0 #:hp-max 20.0 #:sh 20.0 #:sh-max 20.0
                   #:buffs '(271)
                   #:orders (list (enc-unit-order 299 #:target-tag 2001 #:progress 0.0)
                                  (enc-unit-order 883 #:pos '(41.5 . 34.5) #:progress 0.0)))
     ;; Probe carrying Protoss vespene (buff 274)
     (enc-raw-unit #:tag 3002 #:unit-type 84 #:x 32.5 #:y 37.5 #:radius 0.375
                   #:hp 20.0 #:hp-max 20.0 #:sh 20.0 #:sh-max 20.0
                   #:buffs '(274))
     ;; Ally Stalker with 18.0f weapon cooldown
     (enc-raw-unit #:tag 3003 #:unit-type 74 #:x 42.0 #:y 36.0 #:radius 0.625
                   #:hp 80.0 #:hp-max 80.0 #:sh 80.0 #:sh-max 80.0
                   #:weapon-cooldown 18.0)
     ;; Mature burrowed Creep Tumor (ally structure + appended to ally-units)
     (enc-raw-unit #:tag 2099 #:unit-type 137 #:x 44.5 #:y 44.5 #:radius 0.5
                   #:hp 50.0 #:hp-max 50.0 #:burrowed? #t
                   #:orders (list (enc-unit-order 1694 #:pos '(50.5 . 44.5) #:progress 0.25)))
     ;; Enemy Siege Tank (Sieged) with 48.0f (2.14s >= 1.9s) weapon cooldown & Snapshot display_type=2
     (enc-raw-unit #:display-type 2 #:alliance 4 #:owner 2 #:tag 4001 #:unit-type 32
                   #:x 70.5 #:y 70.5 #:radius 0.875 #:hp 175.0 #:hp-max 175.0
                   #:weapon-cooldown 48.0)
     ;; Enemy Hidden shimmer unit (`display_type = 3`, `cloak = 3`)
     (enc-raw-unit #:display-type 3 #:alliance 4 #:owner 2 #:tag 4002 #:unit-type 76
                   #:x 52.0 #:y 52.0 #:radius 0.375 #:hp 40.0 #:hp-max 40.0 #:sh 80.0 #:sh-max 80.0)
     ;; Enemy SCV carrying gas (`buff 273`)
     (enc-raw-unit #:display-type 1 #:alliance 4 #:owner 2 #:tag 4003 #:unit-type 45
                   #:x 72.0 #:y 72.0 #:radius 0.375 #:hp 45.0 #:hp-max 45.0 #:buffs '(273))
     ;; Neutral Mineral Field (`1125` minerals)
     (enc-raw-unit #:alliance 3 #:owner 0 #:tag 9101 #:unit-type 341
                   #:x 26.5 #:y 32.5 #:radius 1.0 #:minerals 1125)
     ;; Neutral Vespene Geyser (`2100` vespene)
     (enc-raw-unit #:alliance 3 #:owner 0 #:tag 9201 #:unit-type 342
                   #:x 26.5 #:y 39.5 #:radius 1.5 #:vespene 2100)))

  (define obs-raw-bytes
    (bytes-append
     (encode-submessage-field 1 player-raw-bytes)
     (apply bytes-append (for/list ([u (in-list unit-msgs)]) (encode-submessage-field 2 u)))
     (encode-submessage-field 3 map-state-bytes)))

  (define obs-inner-bytes
    (bytes-append
     (encode-uint32 9 448)
     (encode-submessage-field 1 (enc-player-common #:minerals 550 #:vespene 225 #:warp-gate-count 2))
     (encode-submessage-field 5 obs-raw-bytes)))

  (define resp-obs-bytes
    (bytes-append
     (encode-submessage-field 2 (enc-action-error 3001 1165 49)) ;; CantBuildTooFarFromCreepSource -> 'roach-warren
     (encode-submessage-field 2 (enc-action-error 3002 883 50))  ;; CantBuildTooFarFromBuildPowerSource -> 'gateway
     (encode-submessage-field 2 (enc-action-error 3001 318 9))   ;; NotEnoughMinerals -> 'command-center
     (encode-submessage-field 3 obs-inner-bytes)))

  (define full-resp-bytes
    (bytes-append
     (encode-submessage-field 10 resp-obs-bytes)
     (encode-int32 99 3)))

  (define decoded-resp (decode-sc2-response full-resp-bytes))
  (define obs-pkt (sc2-response-observation decoded-resp))
  (assert-true! "decoded-sc2-observation-struct" (sc2-observation? obs-pkt))

  (define h (sc2-observation->runtime-obs-hash obs-pkt #:game-info gi #:configured-race 'Protoss))

  ;; Top-level obs keys
  (assert-eq! "obs-frame" (hash-ref h 'frame) 448)
  (assert-eq! "obs-gas-harvesters" (hash-ref h 'gas-harvesters) 3)
  (assert-eq! "obs-vespene-harvesters-alias" (hash-ref h 'vespene-harvesters) 3)
  (assert-eq! "obs-mineral-harvesters" (hash-ref h 'mineral-harvesters) 16)
  (assert-eq! "obs-map-width" (hash-ref h 'map-width) gw)
  (assert-eq! "obs-map-height" (hash-ref h 'map-height) gh)
  (assert-eq! "obs-warp-gate-count" (hash-ref h 'warp-gate-count) 2)

  ;; Power sources
  (define psrcs (hash-ref h 'power-sources))
  (assert-eq! "obs-power-sources-len" (length psrcs) 1)
  (assert-approx! "obs-power-source-x" (hash-ref (first psrcs) 'x) 38.0)
  (assert-approx! "obs-power-source-y" (hash-ref (first psrcs) 'y) 34.0)
  (assert-approx! "obs-power-source-radius" (hash-ref (first psrcs) 'radius) 6.5)
  (assert-eq! "obs-power-source-tag" (hash-ref (first psrcs) 'tag) 2002)

  ;; Action errors & wire-placement-refusals
  (define aerrs (hash-ref h 'action-errors))
  (assert-eq! "obs-action-errors-len" (length aerrs) 3)
  (define wref (hash-ref h 'wire-placement-refusals))
  (assert-true! "wire-refusal-roach-warren-active" (> (hash-ref wref 'roach-warren 0) 448))
  (assert-true! "wire-refusal-gateway-active" (> (hash-ref wref 'gateway 0) 448))
  (assert-true! "wire-refusal-command-center-active" (> (hash-ref wref 'command-center 0) 448))

  ;; Map grids & visibility
  (define mgrids (hash-ref h 'map-grids))
  (assert-true! "map-grids-visibility-bytes" (bytes? (hash-ref mgrids 'visibility)))
  (define vref (hash-ref mgrids 'visibility-ref))
  (assert-true! "map-grids-visibility-ref-proc" (procedure? vref))
  (assert-eq! "visibility-ref-unexplored-0" (vref 10 10) 0)
  (assert-eq! "visibility-ref-fogged-1" (vref 20 20) 1)
  (assert-eq! "visibility-ref-visible-2" (vref 32 32) 2)

  ;; Mineral patches & geysers dual keys
  (define mp0 (first (hash-ref h 'mineral-patches)))
  (assert-eq! "mineral-patch-minerals" (hash-ref mp0 'minerals) 1125)
  (assert-eq! "mineral-patch-mineral-contents" (hash-ref mp0 'mineral-contents) 1125)
  (define gy0 (first (hash-ref h 'geysers)))
  (assert-eq! "geyser-vespene" (hash-ref gy0 'vespene) 2100)
  (assert-eq! "geyser-vespene-contents" (hash-ref gy0 'vespene-contents) 2100)

  ;; Buildings: harvesters, rally-targets, warp-cooldown, symmetric orders, in-transit keys
  (define bldgs (hash-ref h 'ally-buildings))
  (define nex (findf (lambda (b) (= (hash-ref b 'id 0) 2001)) bldgs))
  (define gas-b (findf (lambda (b) (= (hash-ref b 'id 0) 2003)) bldgs))
  (define in-tr (findf (lambda (b) (eq? (hash-ref b 'in-transit? #f) #t)) bldgs))
  (assert-eq! "nexus-assigned-harvesters" (hash-ref nex 'assigned-harvesters) 16)
  (assert-eq! "nexus-ideal-harvesters" (hash-ref nex 'ideal-harvesters) 16)
  (assert-approx! "nexus-warp-cooldown" (hash-ref nex 'warp-cooldown) 0.0)
  (assert-eq! "assimilator-assigned-harvesters" (hash-ref gas-b 'assigned-harvesters) 3)
  (assert-eq! "assimilator-ideal-harvesters" (hash-ref gas-b 'ideal-harvesters) 3)
  (assert-eq! "assimilator-vespene" (hash-ref gas-b 'vespene) 1840)
  (assert-eq! "assimilator-vespene-contents" (hash-ref gas-b 'vespene-contents) 1840)

  (define rts (hash-ref nex 'rally-targets))
  (assert-eq! "nexus-rally-targets-len" (length rts) 2)
  (assert-approx! "nexus-rally-0-x" (hash-ref (first rts) 'x) 26.5)
  (assert-approx! "nexus-rally-0-y" (hash-ref (first rts) 'y) 32.5)
  (assert-eq! "nexus-rally-0-tag" (hash-ref (first rts) 'tag) 9101)
  (assert-eq! "nexus-rally-1-tag" (hash-ref (second rts) 'tag) 0)

  (assert-true! "in-transit-bldg-present" (hash? in-tr))
  (assert-eq! "in-transit-assigned-harvesters" (hash-ref in-tr 'assigned-harvesters) 0)
  (assert-eq! "in-transit-ideal-harvesters" (hash-ref in-tr 'ideal-harvesters) 0)
  (assert-approx! "in-transit-warp-cooldown" (hash-ref in-tr 'warp-cooldown) 0.0)
  (assert-eq! "in-transit-rally-targets" (hash-ref in-tr 'rally-targets) '())

  ;; Symmetric `'orders` keys across units AND buildings
  (define expected-order-keys
    '(ability-id ability_id ability ability-sym target-id target_tag target-unit-tag
      target-x target-y tx ty progress))
  (define nex-ord0 (first (hash-ref nex 'orders)))
  (define aunits (hash-ref h 'ally-units))
  (define p3001 (findf (lambda (u) (= (hash-ref u 'id 0) 3001)) aunits))
  (define p3002 (findf (lambda (u) (= (hash-ref u 'id 0) 3002)) aunits))
  (define s3003 (findf (lambda (u) (= (hash-ref u 'id 0) 3003)) aunits))
  (define u-ord0 (first (hash-ref p3001 'orders)))
  (define u-ord1 (second (hash-ref p3001 'orders)))
  (for ([k (in-list expected-order-keys)])
    (assert-true! (format "bldg-order-has-key-~a" k) (hash-has-key? nex-ord0 k))
    (assert-true! (format "unit-order0-has-key-~a" k) (hash-has-key? u-ord0 k))
    (assert-true! (format "unit-order1-has-key-~a" k) (hash-has-key? u-ord1 k)))
  (assert-eq! "unit-order0-target-id" (hash-ref u-ord0 'target-id) 2001)
  (assert-eq! "unit-order0-target-unit-tag" (hash-ref u-ord0 'target-unit-tag) 2001)
  (assert-approx! "unit-order1-target-x" (hash-ref u-ord1 'target-x) 41.5)
  (assert-approx! "unit-order1-target-y" (hash-ref u-ord1 'target-y) 34.5)

  ;; Worker cargo booleans & weapon-cooldown-frames
  (assert-eq! "probe-3001-carrying-minerals" (hash-ref p3001 'carrying-minerals?) #t)
  (assert-eq! "probe-3001-not-carrying-vespene" (hash-ref p3001 'carrying-vespene?) #f)
  (assert-eq! "probe-3002-not-carrying-minerals" (hash-ref p3002 'carrying-minerals?) #f)
  (assert-eq! "probe-3002-carrying-vespene" (hash-ref p3002 'carrying-vespene?) #t)
  (assert-approx! "stalker-weapon-cooldown-frames" (hash-ref s3003 'weapon-cooldown-frames) 18.0)
  (assert-approx! "stalker-weapon-cooldown-sec" (hash-ref s3003 'weapon-cooldown) (/ 18.0 22.4))

  ;; Creep tumor complete keys
  (define ct0 (first (hash-ref h 'ally-creep-tumors)))
  (for ([k (in-list '(max-hp orders order-count build-progress flying? radius))])
    (assert-true! (format "creep-tumor-has-~a" k) (hash-has-key? ct0 k)))
  (assert-eq! "creep-tumor-max-hp" (hash-ref ct0 'max-hp) 50)
  (assert-eq! "creep-tumor-order-count" (hash-ref ct0 'order-count) 1)
  (assert-approx! "creep-tumor-build-progress" (hash-ref ct0 'build-progress) 1.0)
  (assert-eq! "creep-tumor-flying?" (hash-ref ct0 'flying?) #f)
  (assert-approx! "creep-tumor-radius" (hash-ref ct0 'radius) 0.5)

  ;; Enemy unit weapon-cooldown-frames (>= 1.9s Tank), shimmer (Hidden=3 vs Snapshot=2), & cargo
  (define eunits (hash-ref h 'enemy-units))
  (define etank (findf (lambda (u) (= (hash-ref u 'id 0) 4001)) eunits))
  (define eshim (findf (lambda (u) (= (hash-ref u 'id 0) 4002)) eunits))
  (define escv  (findf (lambda (u) (= (hash-ref u 'id 0) 4003)) eunits))
  (assert-approx! "enemy-tank-weapon-cooldown-frames-48" (hash-ref etank 'weapon-cooldown-frames) 48.0)
  (assert-eq! "enemy-snapshot-2-not-shimmer" (hash-ref etank 'is-shimmer?) #f)
  (assert-eq! "enemy-hidden-3-is-shimmer" (hash-ref eshim 'is-shimmer?) #t)
  (assert-eq! "enemy-scv-carrying-vespene" (hash-ref escv 'carrying-vespene?) #t))

;; -----------------------------------------------------------------------------
;; 3. Order-Verified Terran `'halted` Detection Contract
;; -----------------------------------------------------------------------------
(printf "[3/6] Verifying SCV-order-verified Terran 'halted detection...\n")
(let ()
  (define (mk-terran-obs units [loop 600])
    (sc2-observation->runtime-obs-hash
     (sc2-observation loop (sc2-player-common 1 300 100 30 20 4 16 0 0 0 0)
                      units '() '() (sc2-point3d 32.5 32.5 10.0)
                      '() '() '() '() '() '())
     #:configured-race 'Terran))

  ;; Case A: Incomplete CC with mining SCV standing 2.0t away (`harvest-gather 295`, NOT building!) -> halted = #t
  (define cc-inc
    (sc2-unit 1 1 5001 18 1 (sc2-point3d 64.5 32.5 8.0) 0.0 2.75 0.45 3 #f #t #f
              600.0 1500.0 0.0 0.0 0.0 0.0 0 0 #f #f #f #t #f '() 0 '() 0 0 0.0 0 0 0 0))
  (define scv-mining-nearby
    (sc2-unit 1 1 5101 45 1 (sc2-point3d 63.0 32.5 8.0) 0.0 0.375 1.0 3 #f #t #f
              45.0 45.0 0.0 0.0 0.0 0.0 0 0 #f #f #f #t #f
              (list (sc2-unit-order 295 #f 9101 0.0)) 0 '() 0 0 0.0 0 0 0 0))
  (define rax-addon-inc
    (sc2-unit 1 1 5002 38 1 (sc2-point3d 35.0 30.0 8.0) 0.0 1.0 0.50 3 #f #t #f
              200.0 400.0 0.0 0.0 0.0 0.0 0 0 #f #f #f #t #f '() 0 '() 0 0 0.0 0 0 0 0))
  (define oc-morph-inc
    (sc2-unit 1 1 5003 132 1 (sc2-point3d 32.5 32.5 8.0) 0.0 2.75 0.60 3 #f #t #f
              1500.0 1500.0 0.0 0.0 0.0 0.0 0 0 #f #f #f #t #f '() 0 '() 0 0 0.0 0 0 0 0))

  (define obs-a (mk-terran-obs (list cc-inc scv-mining-nearby rax-addon-inc oc-morph-inc) 600))
  (define bldgs-a (hash-ref obs-a 'ally-buildings))
  (assert-eq! "halted-true-when-nearby-scv-only-mining"
              (hash-ref (findf (lambda (b) (= (hash-ref b 'id) 5001)) bldgs-a) 'halted) #t)
  (assert-eq! "incomplete-addon-never-halted"
              (hash-ref (findf (lambda (b) (= (hash-ref b 'id) 5002)) bldgs-a) 'halted) #f)
  (assert-eq! "morphing-orbital-never-halted"
              (hash-ref (findf (lambda (b) (= (hash-ref b 'id) 5003)) bldgs-a) 'halted) #f)

  ;; Case B: SCV has active `orders[0] = BUILD_COMMANDCENTER (318)` near `(64.5, 32.5)` -> halted = #f
  (define scv-building
    (sc2-unit 1 1 5102 45 1 (sc2-point3d 62.0 32.5 8.0) 0.0 0.375 1.0 3 #f #t #f
              45.0 45.0 0.0 0.0 0.0 0.0 0 0 #f #f #f #t #f
              (list (sc2-unit-order 318 (sc2-point3d 64.5 32.5 8.0) 0 0.0)) 0 '() 0 0 0.0 0 0 0 0))
  (define obs-b (mk-terran-obs (list cc-inc scv-building) 604))
  (assert-eq! "halted-false-when-scv-has-active-build-order"
              (hash-ref (first (hash-ref obs-b 'ally-buildings)) 'halted) #f)

  ;; Case C: SCV 18t away dispatched with `orders[0] = SMART (1)` targeting `cc.tag (5001)` -> halted = #f
  (define scv-resuming-smart
    (sc2-unit 1 1 5103 45 1 (sc2-point3d 46.5 32.5 8.0) 0.0 0.375 1.0 3 #f #t #f
              45.0 45.0 0.0 0.0 0.0 0.0 0 0 #f #f #f #t #f
              (list (sc2-unit-order 1 #f 5001 0.0)) 0 '() 0 0 0.0 0 0 0 0))
  (define obs-c (mk-terran-obs (list cc-inc scv-resuming-smart) 608))
  (assert-eq! "halted-false-when-scv-smart-targets-bldg-tag"
              (hash-ref (first (hash-ref obs-c 'ally-buildings)) 'halted) #f))

;; -----------------------------------------------------------------------------
;; 4. WarpGate `'warp-cooldown` + `fairplay-step-result->sc2-raw-actions` + Reconciliation
;; -----------------------------------------------------------------------------
(printf "[4/6] Verifying WarpGate warp-cooldown stamping & warp_gate_count reconciliation...\n")
(let ()
  (hash-clear! SC2-WARPGATE-COOLDOWN-UNTIL)
  (hash-clear! SC2-WARPGATE-WARP-START-LOOP)
  (hash-clear! SC2-WARPGATE-HARD-CD-UNTIL)
  (set-box! SC2-WARPGATE-PREV-LIVE-READY 0)
  (set-box! SC2-WARPGATE-LAST-LOOP 0)

  (define wg-u
    (sc2-unit 1 1 7701 133 1 (sc2-point3d 36.5 34.5 8.0) 0.0 1.5 1.0 3 #f #t #f
              500.0 500.0 500.0 500.0 0.0 0.0 0 0 #f #f #f #t #f '() 0 '() 0 0 0.0 0 0 0 0))
  (define (mk-wg-obs loop wg-ready-cnt [act-errs '()])
    (sc2-observation->runtime-obs-hash
     (sc2-observation loop
                      (sc2-player-common 1 400 200 46 30 10 20 0 0 wg-ready-cnt 0)
                      (list wg-u) '() '() (sc2-point3d 36.5 34.5 10.0)
                      '() '() '() act-errs '() '())
     #:configured-race 'Protoss))

  ;; Initial ready state at loop 200
  (define obs0 (mk-wg-obs 200 1))
  (define wg0 (first (hash-ref obs0 'ally-buildings)))
  (assert-approx! "warpgate-initial-cooldown-zero" (hash-ref wg0 'warp-cooldown) 0.0)
  (assert-eq! "warpgate-initial-not-busy" (hash-ref wg0 'busy?) #f)

  ;; Emit Warp-In Stalker (1414) through v2 `fairplay-step-result->sc2-raw-actions` at loop 200
  (define fb200
    (attention-feedback 200 36.5 34.5 24.0 18.0 #t 'base-1 16 120.0 100.0 20.0 4 (hasheqv)))
  (define tel0 (fairplay-telemetry 1 0 1 1 0 0 0 120.0 100.0 20.0))
  (define fp-res
    (fairplay-step-result
     #f
     (list (fairplay-unit-cmd 1414 'point 38.0 36.0 0 '(7701) #f))
     fb200
     tel0))
  (define raw-acts (fairplay-step-result->sc2-raw-actions fp-res))
  (assert-eq! "fairplay-emits-1-raw-action" (length raw-acts) 1)
  (assert-eq! "warpgate-cooldown-until-stamped-715"
              (hash-ref SC2-WARPGATE-COOLDOWN-UNTIL 7701 0) 715)

  ;; Next tick at loop 220 (`warp_gate_count = 0`): cooldown active (`495 / 22.4 = 22.098s`)
  (define obs1 (mk-wg-obs 220 0))
  (define wg1 (first (hash-ref obs1 'ally-buildings)))
  (assert-approx! "warpgate-cooling-down-seconds" (hash-ref wg1 'warp-cooldown) (/ 495.0 22.4) 1e-2)
  (assert-eq! "warpgate-cooling-down-busy" (hash-ref wg1 'busy?) #t)

  ;; Chronoboosted completion at loop 540 (`>= 280f` elapsed, `warp_gate_count` steps UP `0 -> 1`)
  (define obs2 (mk-wg-obs 540 1))
  (define wg2 (first (hash-ref obs2 'ally-buildings)))
  (assert-approx! "warpgate-reconciled-ready-by-warp-gate-count" (hash-ref wg2 'warp-cooldown) 0.0)
  (assert-eq! "warpgate-reconciled-not-busy" (hash-ref wg2 'busy?) #f))

;; -----------------------------------------------------------------------------
;; 5. `'pending-supply-points` Contract (8 per Depot/Pylon/Overlord, 0 for TownHall)
;; -----------------------------------------------------------------------------
(printf "[5/6] Verifying 'pending-supply-points (8 per provider, 0 for TownHalls, zero double-count)...\n")
(let ()
  ;; 1 incomplete Depot at (36, 30) with its actively building SCV + 1 SCV walking to 2nd Depot at (42, 30)
  ;; + 1 incomplete Pylon + 1 Overlord Egg + 1 incomplete Command Center (must contribute 0!)
  (define dep1
    (sc2-unit 1 1 6001 19 1 (sc2-point3d 36.0 30.0 8.0) 0.0 1.0 0.5 3 #f #t #f
              200.0 400.0 0.0 0.0 0.0 0.0 0 0 #f #f #f #t #f '() 0 '() 0 0 0.0 0 0 0 0))
  (define scv-at-dep1
    (sc2-unit 1 1 6011 45 1 (sc2-point3d 35.5 30.0 8.0) 0.0 0.375 1.0 3 #f #t #f
              45.0 45.0 0.0 0.0 0.0 0.0 0 0 #f #f #f #t #f
              (list (sc2-unit-order 319 (sc2-point3d 36.0 30.0 8.0) 0 0.0)) 0 '() 0 0 0.0 0 0 0 0))
  (define scv-walking-dep2
    (sc2-unit 1 1 6012 45 1 (sc2-point3d 33.0 30.0 8.0) 0.0 0.375 1.0 3 #f #t #f
              45.0 45.0 0.0 0.0 0.0 0.0 0 0 #f #f #f #t #f
              (list (sc2-unit-order 319 (sc2-point3d 42.0 30.0 8.0) 0 0.0)) 0 '() 0 0 0.0 0 0 0 0))
  (define pyl1
    (sc2-unit 1 1 6002 60 1 (sc2-point3d 36.0 36.0 8.0) 0.0 1.0 0.4 3 #f #t #f
              100.0 200.0 100.0 200.0 0.0 0.0 0 0 #f #f #f #t #f '() 0 '() 0 0 0.0 0 0 0 0))
  (define ov-egg
    (sc2-unit 1 1 6003 103 1 (sc2-point3d 32.0 34.0 8.0) 0.0 0.5 1.0 3 #f #t #f
              200.0 200.0 0.0 0.0 0.0 0.0 0 0 #f #f #f #t #f
              (list (sc2-unit-order 1344 #f 0 0.5)) 0 '() 0 0 0.0 0 0 0 0))
  (define cc-building
    (sc2-unit 1 1 6004 18 1 (sc2-point3d 64.5 32.5 8.0) 0.0 2.75 0.3 3 #f #t #f
              500.0 1500.0 0.0 0.0 0.0 0.0 0 0 #f #f #f #t #f '() 0 '() 0 0 0.0 0 0 0 0))

  (define obs-sup
    (sc2-observation->runtime-obs-hash
     (sc2-observation 800 (sc2-player-common 1 300 100 23 22 4 18 0 0 0 0)
                      (list dep1 scv-at-dep1 scv-walking-dep2 pyl1 ov-egg cc-building)
                      '() '() (sc2-point3d 32.5 32.5 10.0)
                      '() '() '() '() '() '())
     #:configured-race 'Terran))
  (assert-eq! "pending-supply-count-equals-4" (hash-ref obs-sup 'pending-supply) 4)
  (assert-eq! "pending-supply-points-equals-32-excluding-townhall"
              (hash-ref obs-sup 'pending-supply-points) 32))

;; -----------------------------------------------------------------------------
;; 6. Hard Physical Placement Legality (`lib/sc2-placement.rkt`)
;; -----------------------------------------------------------------------------
(printf "[6/6] Verifying Zerg on-creep SimCity, Protoss powered SimCity & terran-addon-pad-clear?...\n")
(let ()
  (define w 128)
  (define h 128)
  (define (mk-grids #:place-pred [bpred (lambda (_x _y) 1)]
                    #:creep-pred [cpred #f])
    (hash 'width w
          'height h
          'pathing-ref (lambda (x y) (if (and (>= x 8) (< x (- w 8)) (>= y 8) (< y (- h 8))) 1 0))
          'placement-ref (lambda (x y)
                           (if (and (>= x 8) (< x (- w 8)) (>= y 8) (< y (- h 8)))
                               (bpred x y)
                               0))
          'height-ref (lambda (_x _y) 128)
          'creep-ref cpred))

  ;; 6a. Zerg SimCity: Main `(32.5, 32.5)` crept (`r <= 10.5t`), Natural `(64.5, 32.5)` & choke OFF-CREEP!
  (define main-only-creep-ref
    (lambda (ix iy)
      (if (<= (pt-dist2d (+ ix 0.5) (+ iy 0.5) 32.5 32.5) 10.5) 1 0)))
  (define z-grids (mk-grids #:creep-pred main-only-creep-ref))
  (define z-bldgs (list (hasheq 'id 1 'type 'hatchery 'x 32.5 'y 32.5 'build-progress 1.0)))
  (define z-mps (list (hasheq 'id 901 'x 24.5 'y 32.5) (hasheq 'id 902 'x 24.5 'y 34.5)))

  (for ([zsym (in-list '(roach-warren evolution-chamber spawning-pool spine-crawler spore-crawler hydralisk-den))])
    (define-values (zx zy)
      (solve-pro-simcity-layout-placement
       zsym 'Zerg 32.5 32.5 64.5 32.5
       #:enemy-x 100.5 #:enemy-y 100.5
       #:ally-bldgs z-bldgs
       #:mineral-patches z-mps
       #:map-grids z-grids))
    (assert-true! (format "zerg-~a-returns-real-coords" zsym) (and (real? zx) (real? zy)))
    (assert-true! (format "zerg-~a-strictly-on-creep" zsym)
                  (footprint-on-creep? zsym zx zy main-only-creep-ref))
    (assert-true! (format "zerg-~a-falls-back-from-uncrept-natural-to-main" zsym)
                  (< (pt-dist2d zx zy 32.5 32.5) 12.0)))

  ;; 6b. Protoss SimCity: ZERO unpowered fallback when no ready Pylon exists; strictly <= 6.5t when Pylon exists
  (define p-grids (mk-grids))
  (define p-bldgs-no-pylon
    (list (hasheq 'id 1 'type 'nexus 'x 32.5 'y 32.5 'build-progress 1.0)
          (hasheq 'id 2 'type 'pylon 'x 40.0 'y 36.0 'build-progress 0.35))) ;; incomplete Pylon = NO power!
  (define-values (ugx ugy)
    (solve-pro-simcity-layout-placement
     'gateway 'Protoss 32.5 32.5 64.5 32.5
     #:enemy-x 100.5 #:enemy-y 100.5
     #:ally-bldgs p-bldgs-no-pylon
     #:map-grids p-grids))
  (assert-eq! "protoss-gateway-refuses-unpowered-when-zero-ready-pylons-x" ugx #f)
  (assert-eq! "protoss-gateway-refuses-unpowered-when-zero-ready-pylons-y" ugy #f)

  ;; Pylon itself does NOT require power and must still place cleanly!
  (define-values (py-x py-y)
    (solve-pro-simcity-layout-placement
     'pylon 'Protoss 32.5 32.5 64.5 32.5
     #:enemy-x 100.5 #:enemy-y 100.5
     #:ally-bldgs p-bldgs-no-pylon
     #:map-grids p-grids))
  (assert-true! "protoss-pylon-places-without-existing-power" (and (real? py-x) (real? py-y)))

  ;; With 1 ready Pylon at `(42.0, 38.0)` (away from rear mineral shadow), ALL powered structures stay <= 6.5t!
  (define p-bldgs-1pylon
    (list (hasheq 'id 1 'type 'nexus 'x 32.5 'y 32.5 'build-progress 1.0)
          (hasheq 'id 2 'type 'pylon 'x 42.0 'y 38.0 'build-progress 1.0)))
  (for ([psym (in-list '(gateway cybernetics-core forge robotics-facility twilight-council stargate dark-shrine photon-cannon shield-battery))])
    (define-values (px py)
      (solve-pro-simcity-layout-placement
       psym 'Protoss 32.5 32.5 64.5 32.5
       #:enemy-x 100.5 #:enemy-y 100.5
       #:ally-bldgs p-bldgs-1pylon
       #:mineral-patches z-mps
       #:map-grids p-grids))
    (assert-true! (format "protoss-~a-places-with-1-ready-pylon" psym) (and (real? px) (real? py)))
    (assert-true! (format "protoss-~a-strictly-within-pylon-power-radius" psym)
                  (<= (pt-dist2d px py 42.0 38.0) 6.5)))

  ;; 6c. `terran-addon-pad-clear?` checking `(+ bx 2.5), (- by 0.5)` 2x2 pad `(33.0, 30.0)`
  (define rax-b (hasheq 'id 10 'type 'barracks 'x 30.5 'y 30.5 'build-progress 1.0))
  (define obs-clear
    (hash 'map-grids (mk-grids)
          'ally-buildings (list rax-b)
          'enemy-buildings '()
          'enemy-units '()
          'mineral-patches '()
          'geysers '()
          'neutral-units '()))
  (assert-eq! "terran-addon-pad-clear-on-open-ground"
              (terran-addon-pad-clear? 30.5 30.5 obs-clear) #t)

  ;; Blocked by unbuildable tile at (33, 30)
  (define obs-unbuildable
    (hash-set obs-clear 'map-grids
              (mk-grids #:place-pred (lambda (ix iy) (if (and (= ix 33) (= iy 30)) 0 1)))))
  (assert-eq! "terran-addon-pad-blocked-by-terrain"
              (terran-addon-pad-clear? 30.5 30.5 obs-unbuildable) #f)

  ;; Blocked by creep at (32, 29)
  (define obs-creep
    (hash-set obs-clear 'map-grids
              (mk-grids #:creep-pred (lambda (ix iy) (if (and (= ix 32) (= iy 29)) 1 0)))))
  (assert-eq! "terran-addon-pad-blocked-by-creep"
              (terran-addon-pad-clear? 30.5 30.5 obs-creep) #f)

  ;; Blocked by adjacent Supply Depot at `(33.0, 30.0)`
  (define obs-occupied
    (hash-set obs-clear 'ally-buildings
              (list rax-b (hasheq 'id 11 'type 'supply-depot 'x 33.0 'y 30.0 'build-progress 1.0))))
  (assert-eq! "terran-addon-pad-blocked-by-depot"
              (terran-addon-pad-clear? 30.5 30.5 obs-occupied) #f))

;; -----------------------------------------------------------------------------
;; 7. RFC 6455 WebSocket Frame Fragmentation, Ping/Pong & Truncated EOF Resilience
;; -----------------------------------------------------------------------------
(printf "[7/7] Verifying RFC 6455 WebSocket fragmentation, Ping/Pong & EOF resilience...\n")
(let ()
  (define-values (s->c-in s->c-out) (make-pipe))
  (define-values (c->s-in c->s-out) (make-pipe))
  (define conn (sc2-ws-conn "127.0.0.1" 5000 "/sc2api" s->c-in c->s-out #f 1))

  ;; Write fragment 1 (opcode=2 binary, fin=0): #"SC2-"
  (write-bytes (bytes #x02 4) s->c-out)
  (write-bytes #"SC2-" s->c-out)
  ;; Interleaved Ping frame (opcode=9, fin=1): #"hb"
  (write-bytes (bytes #x89 2) s->c-out)
  (write-bytes #"hb" s->c-out)
  ;; Continuation fragment 2 (opcode=0, fin=1): #"PROTO-OK"
  (write-bytes (bytes #x80 8) s->c-out)
  (write-bytes #"PROTO-OK" s->c-out)
  (flush-output s->c-out)

  (define reassembled (sc2-ws-recv-binary! conn))
  (assert-eq! "ws-fragmented-reassembly-with-interleaved-ping"
              reassembled #"SC2-PROTO-OK")
  ;; Verify automatic masked Pong frame (opcode=10 -> #x8A, masked len=2 -> #x82) emitted on c->s
  (define pong-hdr (read-bytes 2 c->s-in))
  (define pong-mask (read-bytes 4 c->s-in))
  (define pong-body (read-bytes 2 c->s-in))
  (assert-eq! "ws-auto-pong-opcode-and-mask-bit" pong-hdr (bytes #x8A #x82))
  (assert-eq! "ws-auto-pong-payload-roundtrip"
              (mask-ws-payload pong-body pong-mask) #"hb")

  ;; Truncated mid-frame EOF must return `eof` cleanly and mark connection closed without raising
  (write-bytes (bytes #x82 10) s->c-out)
  (write-bytes #"short" s->c-out)
  (close-output-port s->c-out)
  (assert-true! "ws-truncated-frame-returns-eof" (eof-object? (sc2-ws-recv-binary! conn)))
  (assert-eq! "ws-truncated-frame-marks-closed" (sc2-ws-conn-closed? conn) #t))

;; -----------------------------------------------------------------------------
;; 8. Wave 28: Pro-Deep Spatial Potential Scorer, 0.00t Ramp Seal & Pylon Dispersion
;; -----------------------------------------------------------------------------
(printf "[8/8] Verifying 0.00t Terran ramp seal, +x addon-swap cluster, TvZ nat wall & Protoss Pylon dispersion...\n")
(let ()
  (define w 128)
  (define h 128)
  ;; 8a. `sc2-grid-pathable?` polymorphic contract
  (define test-pgrid
    (hash 'width w 'height h
          'pathing-ref (lambda (x y) (if (and (= x 40) (= y 40)) 0 1))
          'placement-ref (lambda (_x _y) 1)
          'height-ref (lambda (_x _y) 128)))
  (assert-eq! "sc2-grid-pathable-nil-default" (sc2-grid-pathable? #f 50.5 50.5 #t) #t)
  (assert-eq! "sc2-grid-pathable-oob-false" (sc2-grid-pathable? test-pgrid -2.0 50.0 #t) #f)
  (assert-eq! "sc2-grid-pathable-open-cell" (sc2-grid-pathable? test-pgrid 41.5 40.5 #f) #t)
  (assert-eq! "sc2-grid-pathable-blocked-cell" (sc2-grid-pathable? test-pgrid 40.5 40.5 #t) #f)
  (assert-eq! "sc2-grid-pathable-direct-fn"
              (sc2-grid-pathable? (lambda (x y) (and (= x 12) (= y 15))) 12.4 15.2 #f) #t)

  ;; Helper: edge-to-edge Chebyshev gap between two axis-aligned footprints `(hw1, hh1)` and `(hw2, hh2)`
  (define (edge-gap x1 y1 hw1 hh1 x2 y2 hw2 hh2)
    (max 0.0
         (- (abs (- x1 x2)) (+ hw1 hw2))
         (- (abs (- y1 y2)) (+ hh1 hh2))))

  ;; 8b. Analytical & terrain-backed 0.00t Terran Main-Ramp Seal (`Depot + Barracks + Depot`)
  (for ([cfg (in-list '((32.5 32.5 64.5 32.5 east)
                        (96.5 96.5 64.5 96.5 west)
                        (32.5 32.5 56.5 56.5 diag-ne)))])
    (define bx (first cfg))
    (define by (second cfg))
    (define nx (third cfg))
    (define ny (fourth cfg))
    (define tag (fifth cfg))
    (define aw (solve-terran-ramp-wall-analytical bx by nx ny))
    (define d1 (hash-ref aw 'depot-1))
    (define d2 (hash-ref aw 'depot-2))
    (define rx (hash-ref aw 'barracks))
    (define g1 (edge-gap (car d1) (cdr d1) 1.0 1.0 (car rx) (cdr rx) 1.5 1.5))
    (define g2 (edge-gap (car d2) (cdr d2) 1.0 1.0 (car rx) (cdr rx) 1.5 1.5))
    (assert-approx! (format "analytical-ramp-wall-max-gap-~a" tag) (hash-ref aw 'max-gap) 0.0 0.01)
    (assert-approx! (format "analytical-ramp-wall-d1-rax-edge-gap-~a" tag) g1 0.0 0.01)
    (assert-approx! (format "analytical-ramp-wall-d2-rax-edge-gap-~a" tag) g2 0.0 0.01))

  ;; Construct realistic high-ground Main plateau (`x <= 45, 18 <= y <= 50`, height=144) with a
  ;; 4-tile-wide ramp at `x in {46, 47}, y in {31..34}` (height=136, unbuildable, pathable) leading
  ;; to Natural `(64.5, 32.5)` (`height=128`) and a Natural choke at `x in {74..76}, y in {29..36}`.
  (define (mk-terran-plateau-grids)
    (define (in-main-plat? x y) (and (<= 16 x 45) (<= 18 y 50)))
    (define (in-main-ramp? x y) (and (<= 46 x 47) (<= 31 y 34)))
    (define (in-nat-area? x y) (and (<= 48 x 73) (<= 18 y 50)))
    (define (in-nat-choke? x y) (and (<= 74 x 76) (<= 29 y 36)))
    (define (in-outer-map? x y) (and (> x 76) (< x 120) (>= y 12) (< y 120)))
    (define (walkable? x y)
      (or (in-main-plat? x y) (in-main-ramp? x y) (in-nat-area? x y) (in-nat-choke? x y) (in-outer-map? x y)))
    (define (buildable? x y)
      (and (walkable? x y) (not (in-main-ramp? x y))))
    (hash 'width w
          'height h
          'pathing-ref (lambda (x y) (if (walkable? x y) 1 0))
          'placement-ref (lambda (x y) (if (buildable? x y) 1 0))
          'height-ref (lambda (x y)
                        (cond
                          [(in-main-plat? x y) 144]
                          [(in-main-ramp? x y) 136]
                          [else 128]))
          'creep-ref #f))

  (define t-grids (mk-terran-plateau-grids))
  (define t-mps (list (hasheq 'id 901 'x 24.5 'y 30.5)
                      (hasheq 'id 902 'x 24.5 'y 32.5)
                      (hasheq 'id 903 'x 24.5 'y 34.5)))
  (define tw (solve-terran-ramp-wall 32.5 32.5 64.5 32.5 #:map-grids t-grids))
  (assert-true! "terrain-ramp-wall-found" (hash? tw))
  (assert-approx! "terrain-ramp-wall-zero-max-gap" (hash-ref tw 'max-gap) 0.0 0.01)

  ;; Sequential Terran opening placement: Depot #1 -> Barracks #1 -> Depot #2 -> Barracks #2 -> Factory #1 -> Starport #1
  (define t-bldgs (list (hasheq 'id 1 'type 'command-center 'x 32.5 'y 32.5 'build-progress 1.0)))
  (define (place-and-append-terran! sym id #:enemy-race [er 'Zerg] #:pdir [pdir 'auto])
    (define-values (px py)
      (solve-pro-simcity-layout-placement
       sym 'Terran 32.5 32.5 64.5 32.5
       #:enemy-x 108.5 #:enemy-y 32.5
       #:ally-bldgs t-bldgs
       #:mineral-patches t-mps
       #:map-grids t-grids
       #:enemy-race er
       #:placement-dir pdir))
    (assert-true! (format "terran-seq-place-~a-~a" sym id) (and (real? px) (real? py)))
    (define rec (hasheq 'id id 'type sym 'x px 'y py 'build-progress 1.0))
    (set! t-bldgs (append t-bldgs (list rec)))
    rec)

  (define sd1-rec (place-and-append-terran! 'supply-depot 101))
  (define rax1-rec (place-and-append-terran! 'barracks 102))
  (define sd2-rec (place-and-append-terran! 'supply-depot 103))
  ;; Barracks #1 MUST seal the two ramp Depots with 0.00t edge gap (fixing the 2.24t empty-slot leak!)
  (assert-approx! "seq-ramp-sd1-rax1-zero-gap"
                  (edge-gap (hash-ref sd1-rec 'x) (hash-ref sd1-rec 'y) 1.0 1.0
                            (hash-ref rax1-rec 'x) (hash-ref rax1-rec 'y) 1.5 1.5)
                  0.0 0.01)
  (assert-approx! "seq-ramp-sd2-rax1-zero-gap"
                  (edge-gap (hash-ref sd2-rec 'x) (hash-ref sd2-rec 'y) 1.0 1.0
                            (hash-ref rax1-rec 'x) (hash-ref rax1-rec 'y) 1.5 1.5)
                  0.0 0.01)

  ;; 8c. Terran `+x` Addon-Swap Cluster Potential (`Barracks` #2, `Factory` #1, `Starport` #1)
  (assert-true! "terran-prod-potential-rewards-clear-addon-pad"
                (> (- (score-pro-deep-terran-prod-potential 36.5 26.5 '() #t 32.5 32.5 44.5 32.5)
                      (score-pro-deep-terran-prod-potential 36.5 26.5 '() #f 32.5 32.5 44.5 32.5))
                   300.0))
  (assert-true! "terran-prod-potential-rewards-collinear-swap-column"
                (> (score-pro-deep-terran-prod-potential 36.5 31.5 '((36.5 . 26.5)) #t 32.5 32.5 44.5 32.5)
                   (score-pro-deep-terran-prod-potential 27.5 44.5 '((36.5 . 26.5)) #t 32.5 32.5 44.5 32.5)))

  (define rax2-rec (place-and-append-terran! 'barracks 104))
  (define fac1-rec (place-and-append-terran! 'factory 105))
  (define sp1-rec (place-and-append-terran! 'starport 106))
  (define main-cluster (list rax2-rec fac1-rec sp1-rec))
  (for ([fac (in-list main-cluster)])
    (define fx (hash-ref fac 'x))
    (define fy (hash-ref fac 'y))
    (define obs-f (hash 'map-grids t-grids 'ally-buildings t-bldgs 'enemy-buildings '() 'enemy-units '()
                        'mineral-patches t-mps 'geysers '() 'neutral-units '()))
    (assert-eq! (format "terran-cluster-addon-pad-clear-~a" (hash-ref fac 'id))
                (terran-addon-pad-clear? fx fy obs-f) #t)
    (define nn-d
      (apply min (for/list ([other (in-list main-cluster)] #:unless (= (hash-ref other 'id) (hash-ref fac 'id)))
                   (pt-dist2d fx fy (hash-ref other 'x) (hash-ref other 'y)))))
    (assert-true! (format "terran-cluster-nn-within-6.5t-~a" (hash-ref fac 'id))
                  (<= nn-d 6.5)))
  ;; Verify collinear X column alignment across main production facilities
  (assert-true! "terran-cluster-collinear-x-alignment"
                (or (<= (abs (- (hash-ref rax2-rec 'x) (hash-ref fac1-rec 'x))) 0.25)
                    (<= (abs (- (hash-ref fac1-rec 'x) (hash-ref sp1-rec 'x))) 0.25)))

  ;; TvZ Natural Choke Depot & Bunker walling once Natural CC is established
  (set! t-bldgs (append t-bldgs (list (hasheq 'id 107 'type 'command-center 'x 64.5 'y 32.5 'build-progress 1.0))))
  (define tvz-bunk (place-and-append-terran! 'bunker 108 #:enemy-race 'Zerg #:pdir 'natural-wall))
  (define tvz-nat-dep (place-and-append-terran! 'supply-depot 109 #:enemy-race 'Zerg #:pdir 'auto))
  (assert-true! "tvz-natural-bunker-at-natural-choke"
                (<= (pt-dist2d (hash-ref tvz-bunk 'x) (hash-ref tvz-bunk 'y) 64.5 32.5) 16.0))
  (assert-true! "tvz-natural-depot-at-natural-choke"
                (<= (pt-dist2d (hash-ref tvz-nat-dep 'x) (hash-ref tvz-nat-dep 'y) 64.5 32.5) 16.0))

  ;; 8d. Protoss Pairwise Power-Dispersion & Natural Perimeter Pylon Potential
  (assert-true! "protoss-pylon-potential-penalizes-under-6t-clump"
                (< (- (score-pro-deep-protoss-pylon-potential 38.0 35.0 '((36.0 . 35.0)) 32.5 32.5 64.5 32.5 45.0 32.5)
                      (score-pro-deep-protoss-pylon-potential 43.0 35.0 '((36.0 . 35.0)) 32.5 32.5 64.5 32.5 45.0 32.5))
                   -150.0))
  (assert-true! "protoss-pylon-potential-exempts-repower-mode"
                (> (score-pro-deep-protoss-pylon-potential 38.0 35.0 '((36.0 . 35.0)) 32.5 32.5 64.5 32.5 45.0 32.5
                                                           #:repower-mode? #t)
                   (score-pro-deep-protoss-pylon-potential 38.0 35.0 '((36.0 . 35.0)) 32.5 32.5 64.5 32.5 45.0 32.5
                                                           #:repower-mode? #f)))
  (assert-true! "protoss-pylon-potential-exempts-artosis-3plus-redundancy"
                (> (score-pro-deep-protoss-pylon-potential 38.0 35.0 '((36.0 . 35.0)) 32.5 32.5 64.5 32.5 45.0 32.5
                                                           #:artosis-3plus-mode? #t)
                   (score-pro-deep-protoss-pylon-potential 38.0 35.0 '((36.0 . 35.0)) 32.5 32.5 64.5 32.5 45.0 32.5
                                                           #:artosis-3plus-mode? #f)))
  (assert-true! "protoss-pylon-potential-rewards-natural-zone"
                (> (score-pro-deep-protoss-pylon-potential 62.0 35.0 '((36.0 . 35.0)) 32.5 32.5 64.5 32.5 45.0 32.5
                                                           #:want-natural-zone? #t)
                   (score-pro-deep-protoss-pylon-potential 36.0 42.0 '((36.0 . 35.0)) 32.5 32.5 64.5 32.5 45.0 32.5
                                                           #:want-natural-zone? #t)))

  ;; Sequential PvT Pylon placement: Pylon #1 (Main), Pylon #2 (Natural perimeter!), Pylon #3, Pylon #4 -> 0 pairs < 5.0t!
  (define pvt-bldgs (list (hasheq 'id 201 'type 'nexus 'x 32.5 'y 32.5 'build-progress 1.0)))
  (define pvt-pylons '())
  (for ([pid (in-list '(211 212 213 214))])
    (define-values (px py)
      (solve-pro-simcity-layout-placement
       'pylon 'Protoss 32.5 32.5 64.5 32.5
       #:enemy-x 108.5 #:enemy-y 32.5
       #:ally-bldgs pvt-bldgs
       #:mineral-patches t-mps
       #:map-grids t-grids
       #:enemy-race 'Terran
       #:placement-dir 'auto))
    (assert-true! (format "pvt-pylon-placed-~a" pid) (and (real? px) (real? py)))
    (define prec (hasheq 'id pid 'type 'pylon 'x px 'y py 'build-progress 1.0))
    (set! pvt-bldgs (append pvt-bldgs (list prec)))
    (set! pvt-pylons (append pvt-pylons (list prec))))
  (define pyl2 (second pvt-pylons))
  (assert-true! "pvt-pylon2-anchors-natural-perimeter"
                (<= (pt-dist2d (hash-ref pyl2 'x) (hash-ref pyl2 'y) 64.5 32.5) 14.5))
  (for* ([i (in-range (length pvt-pylons))]
         [j (in-range (add1 i) (length pvt-pylons))])
    (define pi-rec (list-ref pvt-pylons i))
    (define pj-rec (list-ref pvt-pylons j))
    (define d-ij (pt-dist2d (hash-ref pi-rec 'x) (hash-ref pi-rec 'y)
                            (hash-ref pj-rec 'x) (hash-ref pj-rec 'y)))
    (assert-true! (format "pvt-pylon-dispersion-ge-6t-~a-~a" i j) (>= d-ij 6.0)))

  ;; Artosis >= 3-structure single-Pylon redundancy exemption: places backup Pylon powering the cluster
  (define artosis-bldgs
    (list (hasheq 'id 301 'type 'nexus 'x 32.5 'y 32.5 'build-progress 1.0)
          (hasheq 'id 302 'type 'nexus 'x 64.5 'y 32.5 'build-progress 1.0)
          (hasheq 'id 303 'type 'pylon 'x 62.0 'y 36.0 'build-progress 1.0)
          (hasheq 'id 310 'type 'pylon 'x 36.0 'y 26.0 'build-progress 1.0)
          (hasheq 'id 311 'type 'gateway 'x 39.5 'y 23.5 'build-progress 1.0 'powered? #t)
          (hasheq 'id 312 'type 'gateway 'x 39.5 'y 28.5 'build-progress 1.0 'powered? #t)
          (hasheq 'id 313 'type 'cybernetics-core 'x 33.5 'y 23.5 'build-progress 1.0 'powered? #t)))
  (define-values (bkx bky)
    (solve-pro-simcity-layout-placement
     'pylon 'Protoss 32.5 32.5 64.5 32.5
     #:enemy-x 108.5 #:enemy-y 32.5
     #:ally-bldgs artosis-bldgs
     #:mineral-patches t-mps
     #:map-grids t-grids
     #:enemy-race 'Terran
     #:placement-dir 'main))
  (assert-true! "protoss-artosis-3bldg-backup-pylon-placed" (and (real? bkx) (real? bky)))
  (define repowered-cnt
    (count (lambda (gb)
             (<= (pt-dist2d bkx bky (hash-ref gb 'x) (hash-ref gb 'y)) 6.5))
           (drop artosis-bldgs 4)))
  (assert-true! "protoss-artosis-backup-pylon-dual-powers-cluster" (>= repowered-cnt 2))

  ;; 8e. Wave 29 Home-Territory Wall Invariant (Pylon AIE #5175399/#5175266/#5176694) & Diagonal 0.00t Ramp Wall
  (define (mk-pylon-aie-grids)
    (hash 'width 200
          'height 200
          'pathing-ref (lambda (x y) (if (and (<= 16 x 188) (<= 16 y 188)) 1 0))
          'placement-ref (lambda (x y) (if (and (<= 16 x 188) (<= 16 y 188)) 1 0))
          'height-ref (lambda (_x _y) 128)
          'creep-ref #f))
  (define paie-grids (mk-pylon-aie-grids))
  (for ([spawn-cfg (in-list (list (list 72.5 171.5 96.5 162.5 175.5 76.5 "p1-top-left")
                                  (list 175.5 76.5 151.5 85.5 72.5 171.5 "p2-bottom-right")))])
    (define bx (first spawn-cfg))
    (define by (second spawn-cfg))
    (define nx (third spawn-cfg))
    (define ny (fourth spawn-cfg))
    (define ex (fifth spawn-cfg))
    (define ey (sixth spawn-cfg))
    (define lbl (seventh spawn-cfg))
    ;; Even when natural anchor is corrupted onto enemy natural/main (e.g. sim-nx=ex, sim-ny=ey),
    ;; sanitize-home-natural-anchor & solve-protoss-matchup-wall MUST stay in own home territory!
    (define-values (snx sny)
      (sanitize-home-natural-anchor bx by ex ey ex ey 200.0 200.0 #f))
    (assert-true! (format "pylon-aie-sanitize-nat-legal-~a" lbl)
                  (home-wall-point-legal? snx sny bx by ex ey #f))
    (define pvz-wall-clean
      (solve-protoss-matchup-wall bx by nx ny 'Zerg #:enemy-x ex #:enemy-y ey #:map-grids paie-grids))
    (assert-true! (format "pylon-aie-pvz-wall-found-~a" lbl) (hash? pvz-wall-clean))
    (for ([k (in-list '(pylon slot-1 slot-2 door))])
      (define pt (hash-ref pvz-wall-clean k))
      (assert-true! (format "pylon-aie-pvz-wall-~a-home-legal-~a" k lbl)
                    (and (home-wall-point-legal? (car pt) (cdr pt) bx by ex ey #f)
                         (<= (pt-dist2d (car pt) (cdr pt) bx by) HOME-WALL-MAX-EUCLID-DIST)
                         (< (pt-dist2d (car pt) (cdr pt) bx by)
                            (pt-dist2d (car pt) (cdr pt) ex ey)))))
    ;; Direct natural-wall Pylon with corrupted sim-nx=ex, sim-ny=ey MUST still anchor at own side!
    (define-values (wpx wpy)
      (solve-pro-simcity-layout-placement
       'pylon 'Protoss nx ny ex ey
       #:enemy-x ex #:enemy-y ey
       #:ally-bldgs (list (hasheq 'id 1 'type 'nexus 'x bx 'y by 'build-progress 1.0))
       #:map-grids paie-grids
       #:enemy-race 'Zerg
       #:placement-dir 'natural-wall))
    (assert-true! (format "pylon-aie-corrupted-sim-nx-still-home-~a" lbl)
                  (and (real? wpx) (real? wpy)
                       (home-wall-point-legal? wpx wpy bx by ex ey #f)
                       (> (pt-dist2d wpx wpy ex ey) 60.0)))
    ;; Terran & Zerg natural walls also enforce home-wall-point-legal? under corrupted natural anchor
    (define tvz-nat-w
      (solve-terran-natural-wall bx by ex ey #:enemy-x ex #:enemy-y ey #:map-grids paie-grids))
    (assert-true! (format "pylon-aie-tvz-nat-wall-home-legal-~a" lbl)
                  (and (hash? tvz-nat-w)
                       (let ([bp (hash-ref tvz-nat-w 'bunker)])
                         (home-wall-point-legal? (car bp) (cdr bp) bx by ex ey #f))))
    (define zvz-nat-w
      (solve-zerg-natural-wall bx by ex ey #:enemy-x ex #:enemy-y ey #:map-grids paie-grids))
    (assert-true! (format "pylon-aie-zvz-nat-wall-home-legal-~a" lbl)
                  (and (hash? zvz-nat-w)
                       (let ([ep (hash-ref zvz-nat-w 'evolution-chamber)])
                         (home-wall-point-legal? (car ep) (cdr ep) bx by ex ey #f)))))

  ;; Verify ground-bfs <= 48.0t rejects cliff-wrapped candidates that have short Euclidean distance
  (define (fake-bfs x y [_r 0])
    (if (and (<= (abs (- x 96.5)) 4.0) (<= (abs (- y 162.5)) 4.0))
        28.0
        84.0))
  (assert-true! "home-wall-bfs-accepts-reachable-natural"
                (home-wall-point-legal? 96.5 162.5 72.5 171.5 175.5 76.5 fake-bfs))
  (assert-true! "home-wall-bfs-rejects-unreachable-cliff-pocket"
                (not (home-wall-point-legal? 105.5 160.5 72.5 171.5 175.5 76.5 fake-bfs)))

  ;; Verify Ley Lines AIE TvP/TvZ ramp geometry gives 0.00t physical edge gap AND <= 2.55t SUnitInitEvent integer gap
  (define (mk-ley-lines-ramp-grids)
    (define (in-plat? x y) (and (<= 18 x 39) (<= 44 y 72)))
    (define (in-ramp? x y) (and (<= 40 x 41) (<= 53 y 56)))
    (define (in-nat? x y) (and (<= 42 x 74) (<= 40 y 72)))
    (define (walk? x y) (or (in-plat? x y) (in-ramp? x y) (in-nat? x y)))
    (define (build? x y) (and (walk? x y) (not (in-ramp? x y))))
    (hash 'width 168
          'height 168
          'pathing-ref (lambda (x y) (if (walk? x y) 1 0))
          'placement-ref (lambda (x y) (if (build? x y) 1 0))
          'height-ref (lambda (x y) (cond [(in-plat? x y) 144] [(in-ramp? x y) 136] [else 128]))
          'creep-ref #f))
  (define ll-wall (solve-terran-ramp-wall 29.5 58.5 54.5 55.5 #:map-grids (mk-ley-lines-ramp-grids)))
  (assert-true! "ley-lines-ramp-wall-found" (hash? ll-wall))
  (define ll-d1 (hash-ref ll-wall 'depot-1))
  (define ll-d2 (hash-ref ll-wall 'depot-2))
  (define ll-rx (hash-ref ll-wall 'barracks))
  (assert-approx! "ley-lines-ramp-wall-max-gap-zero" (hash-ref ll-wall 'max-gap) 0.0 0.01)
  (assert-approx! "ley-lines-ramp-wall-d1-rax-zero-edge-gap"
                  (edge-gap (car ll-d1) (cdr ll-d1) 1.0 1.0 (car ll-rx) (cdr ll-rx) 1.5 1.5) 0.0 0.01)
  (assert-approx! "ley-lines-ramp-wall-d2-rax-zero-edge-gap"
                  (edge-gap (car ll-d2) (cdr ll-d2) 1.0 1.0 (car ll-rx) (cdr ll-rx) 1.5 1.5) 0.0 0.01)
  (assert-true! "ley-lines-ramp-wall-d1-rax-exact-2.5t-center-flush"
                (and (<= (abs (- (max (abs (- (car ll-d1) (car ll-rx)))
                                      (abs (- (cdr ll-d1) (cdr ll-rx))))
                                 2.5))
                         0.01)
                     (<= (min (abs (- (car ll-d1) (car ll-rx)))
                              (abs (- (cdr ll-d1) (cdr ll-rx))))
                         2.51)))
  (assert-true! "ley-lines-ramp-wall-d2-rax-exact-2.5t-center-flush"
                (and (<= (abs (- (max (abs (- (car ll-d2) (car ll-rx)))
                                      (abs (- (cdr ll-d2) (cdr ll-rx))))
                                 2.5))
                         0.01)
                     (<= (min (abs (- (car ll-d2) (car ll-rx)))
                              (abs (- (cdr ll-d2) (cdr ll-rx))))
                         2.51)))
  ;; Also verify 45-deg diagonal cliff/ramp achieves 0.00t edge-to-edge gap on all 3 pairs
  (define (mk-diag-45-ramp-grids)
    (define (s x y) (+ x y))
    (define (in-plat? x y) (and (<= 16 x 64) (<= 16 y 64) (<= (s x y) 78)))
    (define (in-ramp? x y) (and (<= 16 x 68) (<= 16 y 68) (<= 79 (s x y) 81) (<= (abs (- x y)) 3)))
    (define (in-nat? x y) (and (<= 16 x 96) (<= 16 y 96) (>= (s x y) 82)))
    (define (walk? x y) (or (in-plat? x y) (in-ramp? x y) (in-nat? x y)))
    (define (build? x y) (and (walk? x y) (not (in-ramp? x y))))
    (hash 'width 128
          'height 128
          'pathing-ref (lambda (x y) (if (walk? x y) 1 0))
          'placement-ref (lambda (x y) (if (build? x y) 1 0))
          'height-ref (lambda (x y) (cond [(in-plat? x y) 144] [(in-ramp? x y) 136] [else 128]))
          'creep-ref #f))
  (define diag-wall (solve-terran-ramp-wall 28.5 28.5 52.5 52.5 #:map-grids (mk-diag-45-ramp-grids)))
  (assert-true! "diag-45-ramp-wall-found" (hash? diag-wall))
  (assert-approx! "diag-45-ramp-wall-zero-max-gap" (hash-ref diag-wall 'max-gap) 0.0 0.01)
  (define dg-d1 (hash-ref diag-wall 'depot-1))
  (define dg-d2 (hash-ref diag-wall 'depot-2))
  (define dg-rx (hash-ref diag-wall 'barracks))
  (assert-approx! "diag-45-ramp-wall-d1-rax-zero-edge-gap"
                  (edge-gap (car dg-d1) (cdr dg-d1) 1.0 1.0 (car dg-rx) (cdr dg-rx) 1.5 1.5) 0.0 0.01)
  (assert-approx! "diag-45-ramp-wall-d2-rax-zero-edge-gap"
                  (edge-gap (car dg-d2) (cdr dg-d2) 1.0 1.0 (car dg-rx) (cdr dg-rx) 1.5 1.5) 0.0 0.01))

(printf "\nALL ~a WIRE SCHEMA & PLACEMENT CONTRACT CHECKS PASSED!\n" total-checks)
