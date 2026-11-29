#lang racket/base

;; =============================================================================
;; Strategy-Bucketed Pro Replay Curves & Scenario Classifiers (Loop 91)
;;
;; Layer-2 re-export facade for pure L0/L1 empirical tables & classifiers in
;; `lib/pro-corpus-data.rkt` (keeping Layer-1 OWM free of L1->L2 upward imports).
;; =============================================================================

(require "../pro-corpus-data.rkt")

(provide SC2-SCENARIO-FRAMES-PER-SEC
         SC2-SECONDS->FRAMES
         PRO-SCENARIO-IDS
         PRO-SCENARIO-MATCHUPS
         PRO-SCENARIO-GRID-STEP-SEC
         PRO-SCENARIO-GRID-MAX-SEC
         PRO-SCENARIO-CURVES
         (struct-out pro-scenario-band)
         (struct-out pro-scenario-bucket)
         pro-scenario-band->list
         pro-scenario-matchup-key
         lookup-pro-scenario-bucket
         pro-scenario-prior-weights
         pro-scenario-workers-at
         pro-scenario-expected-bases-at
         pro-scenario-expected-nat-sec
         pro-scenario-expected-third-sec
         pro-scenario-army-supply-band-at
         pro-scenario-upgrade-milestones
         pro-scenario-metric-at
         pro-scenario-metric-band-at
         pro-scenario-blended-target
         pro-scenario-blended-band
         select-committed-scenario-regime
         pro-scenario-committed-bases-at
         pro-scenario-committed-third-sec
         classify-live-strategic-scenario
         classify-live-strategic-weights
         infer-owm-scenario-weights
         owm-detect-scenario-anomaly)
