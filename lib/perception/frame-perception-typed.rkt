#lang typed/racket/base

;; =============================================================================
;; `lib/perception/frame-perception-typed.rkt`
;; Zero-Chaperone Typed Racket Opaque Bridge to `frame-perception.rkt`.
;;
;; Exposes `FramePerception`, `SpatialGrid`, and `FpEntry` as `#:opaque` types
;; with flat-typed query helpers (primitives, opaque structs, flat lists) so
;; Typed Racket modules (`unit-mode-micro.rkt`, `pro-spellcaster-micro.rkt`,
;; `transport-drop-micro.rkt`, `operation-controller.rkt`) consume the exact
;; same per-frame Layer 1 perception snapshot with ZERO contract-chaperone
;; overhead!
;; =============================================================================

(require typed/racket/base
         typed/racket/unsafe)

(struct FramePerception-Opaque ())
(struct SpatialGrid-Opaque ())
(struct FpEntry-Opaque ())
(struct ThreatSummary-Opaque ())
(define-type FramePerception FramePerception-Opaque)
(define-type SpatialGrid SpatialGrid-Opaque)
(define-type FpEntry FpEntry-Opaque)
(define-type ThreatSummary ThreatSummary-Opaque)

(unsafe-require/typed "frame-perception.rkt"
  ;; Opaque Layer 1 types (zero chaperone wrappers & zero srcloc path leaks)
  [frame-perception? (-> Any Boolean : FramePerception)]
  [spatial-grid? (-> Any Boolean : SpatialGrid)]
  [fp-entry? (-> Any Boolean : FpEntry)]
  [threat-summary? (-> Any Boolean : ThreatSummary)]

  ;; Constants & grid math
  [FP-GRID-CELL-SIZE Float]
  [FP-CYCLONE-LOCK-ON-BUFF-ID Integer]
  [FP-CYCLONE-TETHER-BREAK-RANGE Float]
  [fp-cyclone-lock-active? (-> Any Boolean)]
  [fp-medivac-boosted? (-> Any Boolean)]
  [fp-stim-active? (-> Any Boolean)]
  [FP-DEFAULT-SPLASH-CHECK-RADIUS Float]
  [fp-coord->cell (-> Float Integer)]
  [fp-grid-cell-key (-> Integer Integer Integer)]

  ;; Packed entry flat accessors
  [fp-entry-tag (-> FpEntry Integer)]
  [fp-entry-x (-> FpEntry Float)]
  [fp-entry-y (-> FpEntry Float)]
  [fp-entry-val (-> FpEntry Float)]
  [fp-entry-sup (-> FpEntry Float)]
  [fp-entry-air? (-> FpEntry Boolean)]
  [fp-unit-ground-z (-> Any (U False Float))]
  [fp-entry-bldg? (-> FpEntry Boolean)]
  [fp-entry-sym (-> FpEntry Symbol)]
  [fp-entry-unit (-> FpEntry Any)]
  [fp-entry-flags (-> FpEntry Integer)]
  [fp-entry-combat? (-> FpEntry Boolean)]
  [fp-entry-true-worker? (-> FpEntry Boolean)]
  [fp-entry-anti-air? (-> FpEntry Boolean)]
  [fp-entry-non-combat-scout? (-> FpEntry Boolean)]

  ;; Canonical per-frame threat summary accessors
  [fp-threat-summary (-> FramePerception ThreatSummary)]
  [threat-summary-cloak? (-> ThreatSummary Boolean)]
  [threat-summary-cloak-unit-cnt (-> ThreatSummary Integer)]
  [threat-summary-cloak-bldg-cnt (-> ThreatSummary Integer)]
  [threat-summary-air-combat-cnt (-> ThreatSummary Integer)]
  [threat-summary-ground-atk-air-cnt (-> ThreatSummary Integer)]
  [threat-summary-capital-air-cnt (-> ThreatSummary Integer)]
  [threat-summary-capital-air? (-> ThreatSummary Boolean)]
  [threat-summary-siege-cnt (-> ThreatSummary Integer)]
  [threat-summary-siege? (-> ThreatSummary Boolean)]
  [threat-summary-worker-rush-cnt (-> ThreatSummary Integer)]
  [threat-summary-worker-rush? (-> ThreatSummary Boolean)]
  [threat-summary-drop-cnt (-> ThreatSummary Integer)]
  [threat-summary-drop? (-> ThreatSummary Boolean)]
  [threat-summary-proxy-bldg-cnt (-> ThreatSummary Integer)]
  [threat-summary-proxy? (-> ThreatSummary Boolean)]
  [threat-summary-enemy-prod-bldg-cnt (-> ThreatSummary Integer)]
  [threat-summary-enemy-gas-bldg-cnt (-> ThreatSummary Integer)]
  [threat-summary-enemy-aa-cnt (-> ThreatSummary Integer)]
  [threat-summary-enemy-caster-nonqueen? (-> ThreatSummary Boolean)]
  [threat-summary-ally-bldg-under-attack? (-> ThreatSummary Boolean)]

  ;; FramePerception metadata & spatial grid accessors
  [frame-perception-frame (-> FramePerception Integer)]
  [frame-perception-race (-> FramePerception Symbol)]
  [frame-perception-minerals (-> FramePerception Integer)]
  [frame-perception-vespene (-> FramePerception Integer)]
  [frame-perception-supply-used (-> FramePerception Float)]
  [frame-perception-supply-cap (-> FramePerception Float)]
  [frame-perception-ally-ground-grid (-> FramePerception SpatialGrid)]
  [frame-perception-ally-all-grid (-> FramePerception SpatialGrid)]
  [frame-perception-enemy-ground-grid (-> FramePerception SpatialGrid)]
  [frame-perception-enemy-all-grid (-> FramePerception SpatialGrid)]

  ;; Pre-classified partition list accessors (flat `(Listof Any)` = O(1) `list?` check)
  [frame-perception-ally-combat-units (-> FramePerception (Listof Any))]
  [frame-perception-ally-ground-combat (-> FramePerception (Listof Any))]
  [frame-perception-ally-air-combat (-> FramePerception (Listof Any))]
  [frame-perception-ally-workers (-> FramePerception (Listof Any))]
  [frame-perception-ally-queens (-> FramePerception (Listof Any))]
  [frame-perception-ally-spellcasters (-> FramePerception (Listof Any))]
  [frame-perception-ally-detectors (-> FramePerception (Listof Any))]
  [frame-perception-ally-transports (-> FramePerception (Listof Any))]
  [frame-perception-ally-injured-transfuse (-> FramePerception (Listof Any))]
  [frame-perception-ally-ths (-> FramePerception (Listof Any))]
  [frame-perception-ally-completed-ths (-> FramePerception (Listof Any))]
  [frame-perception-ally-gas-bldgs (-> FramePerception (Listof Any))]
  [frame-perception-ally-in-prog-bldgs (-> FramePerception (Listof Any))]
  [frame-perception-dying-in-progress-bldgs (-> FramePerception (Listof Any))]
  [fp-ally-in-prog-bldgs (-> FramePerception (Listof Any))]
  [fp-dying-in-progress-bldgs (-> FramePerception (Listof Any))]
  [frame-perception-enemy-combat-units (-> FramePerception (Listof Any))]
  [frame-perception-enemy-ground-combat (-> FramePerception (Listof Any))]
  [frame-perception-enemy-air-combat (-> FramePerception (Listof Any))]
  [frame-perception-enemy-workers (-> FramePerception (Listof Any))]
  [frame-perception-enemy-detectors (-> FramePerception (Listof Any))]
  [frame-perception-enemy-cloaked-or-burrowed (-> FramePerception (Listof Any))]
  [frame-perception-enemy-ths (-> FramePerception (Listof Any))]
  [frame-perception-enemies-within-38-of-th (-> FramePerception (Listof Any))]

  ;; Flat-typed spatial grid queries
  [fp-grid-count (-> SpatialGrid Integer)]
  [fp-grid-query-radius (->* (SpatialGrid Real Real Real) (#:include-bldgs? Boolean) (Listof FpEntry))]
  [fp-grid-count-within (->* (SpatialGrid Real Real Real) (#:include-bldgs? Boolean) Integer)]
  [fp-grid-nearest (->* (SpatialGrid Real Real Real) (#:include-bldgs? Boolean) (Option FpEntry))]
  [fp-grid-cluster-score (->* (SpatialGrid Real Real Real) (#:mode Symbol #:include-bldgs? Boolean) Float)]
  [fp-best-enemy-cluster-values
   (->* (FramePerception Real Real Real Real)
        (#:ground-only? Boolean #:mode Symbol #:min-score Real)
        (Values Float Float Float Integer))]

  ;; High-level SpatialGrid-backed tactical & base queries
  [fp-enemy-hostile-near?
   (->* (FramePerception Real Real) (Real #:min-rush-workers Integer) Boolean)]
  [fp-enemy-weapon-attacker-within? (-> FramePerception Real Real Real Boolean)]
  [fp-combat-supply-within (-> FramePerception Real Real Real Boolean Float)]
  [fp-active-enemy-combat-within? (-> FramePerception Real Real Real Boolean)]
  [fp-pad-contested? (->* (FramePerception Real Real) (Real) Boolean)]
  [fp-pad-contest-metrics
   (->* (FramePerception Real Real) (Real Real) (Values Boolean Integer Integer))]
  [fp-enemy-aa-within? (->* (FramePerception Real Real Real) (#:include-bldgs? Boolean) Boolean)]
  [fp-ally-within? (->* (FramePerception Real Real Real) (#:include-bldgs? Boolean) Boolean)]
  [fp-enemy-within? (->* (FramePerception Real Real Real) (#:include-bldgs? Boolean) Boolean)]

  ;; Per-frame memoized splash safety
  [fp-enemy-splash-safe?
   (->* (FramePerception Integer)
        (#:splash-radius Real #:exclude-ally-tag Integer)
        Boolean)]
  [fp-enemy-splash-safe-at?
   (->* (FramePerception Real Real)
        (#:splash-radius Real #:exclude-ally-tag Integer)
        Boolean)]

  ;; O(1) counts, tag lookups & canonical home-perimeter signals
  [fp-ally-count (-> FramePerception Symbol Integer)]
  [fp-ally-in-prog-count (-> FramePerception Symbol Integer)]
  [fp-ally-total-count (-> FramePerception Symbol Integer)]
  [fp-enemy-count (-> FramePerception Symbol Integer)]
  [fp-ally-unit-by-tag (-> FramePerception Integer Any)]
  [fp-enemy-unit-by-tag (-> FramePerception Integer Any)]
  [fp-has-home-economy-base? (-> FramePerception Boolean)]
  [fp-enemy-near-th-14? (-> FramePerception Boolean)]
  [fp-enemy-near-th-26? (-> FramePerception Boolean)]
  [fp-enemy-near-th-38? (-> FramePerception Boolean)]
  [fp-enemy-near-th-40? (-> FramePerception Boolean)]
  [fp-nearest-enemy-to-own-th-dist (-> FramePerception Float)]
  [fp-ally-army-supply (-> FramePerception Float)]
  [fp-ally-army-val (-> FramePerception Float)]
  [fp-enemy-visible-army-val (-> FramePerception Float)]
  [fp-ally-combat-centroid (->* (FramePerception) (Real Real) (Values Float Float Integer))]
  [fp-ally-rich-geyser-count (-> FramePerception Integer)]
  [fp-base-half-depletion-horizon-sec
   (->* (FramePerception) ((Listof Any)) (Values Float Integer Float))]
  [fp-ally-remaining-mining-value
   (->* (FramePerception) ((Listof Any) (Listof Any)) Float)]
  [fp-active-mining-defense-centroid
   (->* (FramePerception)
        ((Listof Any) #:fallback-x Real #:fallback-y Real)
        (Values Float Float Integer))]
  [fp-active-mining-frontier-anchor
   (->* (FramePerception Real Real) ((Listof Any)) (Pairof Float Float))]

  ;; Builder (when constructed directly from Typed Racket tests/callers)
  [build-frame-perception
   (->* (Integer (Listof Any) (Listof Any) (Listof Any) (Listof Any))
        (#:map-grids Any
         #:minerals Integer
         #:vespene Integer
         #:supply-used Real
         #:supply-cap Real
         #:race Symbol
         #:skip-build-order? Boolean)
        FramePerception)])

(provide FramePerception
         SpatialGrid
         FpEntry
         ThreatSummary)

(unsafe-provide frame-perception?
                spatial-grid?
                fp-entry?
                threat-summary?
         FP-GRID-CELL-SIZE
         FP-CYCLONE-LOCK-ON-BUFF-ID FP-CYCLONE-TETHER-BREAK-RANGE
         fp-cyclone-lock-active? fp-medivac-boosted? fp-stim-active?
         FP-DEFAULT-SPLASH-CHECK-RADIUS
         fp-coord->cell
         fp-grid-cell-key
         fp-entry-tag
         fp-entry-x
         fp-entry-y
         fp-entry-val
         fp-entry-sup
         fp-entry-air?
         fp-unit-ground-z
         fp-entry-bldg?
         fp-entry-sym
         fp-entry-unit
         fp-entry-flags
         fp-entry-combat?
         fp-entry-true-worker?
         fp-entry-anti-air?
         fp-entry-non-combat-scout?
         fp-threat-summary
         threat-summary-cloak?
         threat-summary-cloak-unit-cnt
         threat-summary-cloak-bldg-cnt
         threat-summary-air-combat-cnt
         threat-summary-ground-atk-air-cnt
         threat-summary-capital-air-cnt
         threat-summary-capital-air?
         threat-summary-siege-cnt
         threat-summary-siege?
         threat-summary-worker-rush-cnt
         threat-summary-worker-rush?
         threat-summary-drop-cnt
         threat-summary-drop?
         threat-summary-proxy-bldg-cnt
         threat-summary-proxy?
         threat-summary-enemy-prod-bldg-cnt
         threat-summary-enemy-gas-bldg-cnt
         threat-summary-enemy-aa-cnt
         threat-summary-enemy-caster-nonqueen?
         threat-summary-ally-bldg-under-attack?
         frame-perception-frame
         frame-perception-race
         frame-perception-minerals
         frame-perception-vespene
         frame-perception-supply-used
         frame-perception-supply-cap
         frame-perception-ally-ground-grid
         frame-perception-ally-all-grid
         frame-perception-enemy-ground-grid
         frame-perception-enemy-all-grid
         frame-perception-ally-combat-units
         frame-perception-ally-ground-combat
         frame-perception-ally-air-combat
         frame-perception-ally-workers
         frame-perception-ally-queens
         frame-perception-ally-spellcasters
         frame-perception-ally-detectors
         frame-perception-ally-transports
         frame-perception-ally-injured-transfuse
         frame-perception-ally-ths
         frame-perception-ally-completed-ths
         frame-perception-ally-gas-bldgs
         frame-perception-ally-in-prog-bldgs
         frame-perception-dying-in-progress-bldgs
         fp-ally-in-prog-bldgs
         fp-dying-in-progress-bldgs
         frame-perception-enemy-combat-units
         frame-perception-enemy-ground-combat
         frame-perception-enemy-air-combat
         frame-perception-enemy-workers
         frame-perception-enemy-detectors
         frame-perception-enemy-cloaked-or-burrowed
         frame-perception-enemy-ths
         frame-perception-enemies-within-38-of-th
         fp-grid-count
         fp-grid-query-radius
         fp-grid-count-within
         fp-grid-nearest
         fp-grid-cluster-score
         fp-best-enemy-cluster-values
         fp-enemy-hostile-near?
         fp-enemy-weapon-attacker-within?
         fp-combat-supply-within
         fp-active-enemy-combat-within?
         fp-pad-contested?
         fp-pad-contest-metrics
         fp-enemy-aa-within?
         fp-ally-within?
         fp-enemy-within?
         fp-enemy-splash-safe?
         fp-enemy-splash-safe-at?
         fp-ally-count
         fp-ally-in-prog-count
         fp-ally-total-count
         fp-enemy-count
         fp-ally-unit-by-tag
         fp-enemy-unit-by-tag
         fp-has-home-economy-base?
         fp-enemy-near-th-14?
         fp-enemy-near-th-26?
         fp-enemy-near-th-38?
         fp-enemy-near-th-40?
         fp-nearest-enemy-to-own-th-dist
         fp-ally-army-supply
         fp-ally-army-val
         fp-enemy-visible-army-val
         fp-ally-combat-centroid
         fp-ally-rich-geyser-count
         fp-base-half-depletion-horizon-sec
         fp-ally-remaining-mining-value
         fp-active-mining-defense-centroid
         fp-active-mining-frontier-anchor
         build-frame-perception)
