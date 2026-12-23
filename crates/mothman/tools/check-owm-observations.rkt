#lang racket/base

(require json racket/flonum racket/list
         "../../../lib/neural/owm-state-net.rkt")

(define base
  (hasheq 'frame 8064 'our-race "Protoss" 'enemy-race "Terran"
          'our-workers 45 'our-bases 3 'our-army-val-weighted 1725.5
          'own-total-resources-lost 135 'confirmed-enemy-resources-killed 380
          'confirmed-enemy-workers-killed 4 'seen-zerg-foundation-bldgs 6
          'confirmed-enemy-bases 2 'recent-confirmed-empty-pads 1
          'stale-unscouted-pads 3 'confirmed-enemy-gases 2
          'confirmed-or-depleted-gas 1024 'decayed-seen-enemy-workers 9.75
          'seen-primary-prod 3 'seen-tech-prod 2 'seen-tech-tier 0.5
          'seen-enemy-upgrades 2 'visible-enemy-army-val-weighted 325.5
          'fog-retained-army-val-weighted 785.25 'dt-since-enemy-main-or-nat-seen 120
          'dt-since-enemy-combat-seen 13 'nat-delay-sec 24.5 'third-delay-sec 17
          'early-aggro-signal 0.15 'scouted-main #t 'visible-unweighted 275.5))

(define (fixture name input)
  ;; The live Racket wrapper resolves both unset races to Terran before
  ;; invoking the generic constructor, whose standalone unknown prior differs.
  (define (race symbol)
    (define value (hash-ref input symbol))
    (if (equal? value "Unknown") 'Terran (string->symbol value)))
  (define entries
    (sort (for/list ([(key val) (in-hash input)]
                    #:unless (memq key '(scouted-main visible-unweighted)))
            (cons (string->keyword (symbol->string key))
                  (if (memq key '(our-race enemy-race)) (race key) val)))
          keyword<? #:key car))
  (define x
    (owm-obs-features->flvector
     (keyword-apply make-owm-obs-features (map car entries) (map cdr entries) '())))
  (define (field key) (hash-ref input key))
  (define pred
    (evaluate-owm-state-net-flvec
     x
     #:visible-army-val-weighted (field 'visible-enemy-army-val-weighted)
     #:visible-army-val-unweighted (field 'visible-unweighted)
     #:confirmed-bases (field 'confirmed-enemy-bases)
     #:confirmed-gases (field 'confirmed-enemy-gases)
     #:seen-prod-count (+ (field 'seen-primary-prod) (field 'seen-tech-prod))
     #:scouted-enemy-main? (field 'scouted-main)
     #:seen-upgrades (field 'seen-enemy-upgrades)))
  (hasheq 'name name 'input input
          'features (for/list ([v (in-flvector x)]) v)
          'prediction
          (append (list (owm-state-prediction-workers pred)
                        (owm-state-prediction-bases pred)
                        (owm-state-prediction-gases pred)
                        (owm-state-prediction-army-val-p50 pred)
                        (owm-state-prediction-army-val-p80 pred)
                        (owm-state-prediction-army-val-unweighted-p50 pred)
                        (owm-state-prediction-upgrades pred))
                  (for/list ([key (in-list OWM-CLADE-KEYS)])
                    (hash-ref (owm-state-prediction-clade-shares pred) key)))))

(write-json
 (list
  (fixture "mixed-midgame" base)
  (fixture "zerg-morphs-and-confirmed-depletion"
           (hash-set* base 'enemy-race "Zerg"
                      'confirmed-or-depleted-gas 6800 'seen-zerg-foundation-bldgs 19
                      'recent-confirmed-empty-pads 3 'early-aggro-signal 0.91))
  (fixture "protoss-and-limited-pads"
           (hash-set* base 'enemy-race "Protoss" 'confirmed-enemy-bases 1
                      'stale-unscouted-pads 0.49 'visible-unweighted 399.5))
  (fixture "unknown-races-live-default"
           (hash-set* base 'our-race "Unknown" 'enemy-race "Unknown"))
  (fixture "scouted-wipe-with-no-active-production"
           (hash-set* base 'confirmed-enemy-bases 0 'confirmed-enemy-gases 0
                      'visible-enemy-army-val-weighted 0 'visible-unweighted 0
                      'seen-primary-prod 0 'seen-tech-prod 0 'scouted-main #t
                      'fog-retained-army-val-weighted 50000))
  (fixture "bounded-late-game"
           (hash-set* base 'frame 100000 'our-workers 190 'our-bases 28
                      'enemy-race "Zerg" 'seen-zerg-foundation-bldgs 100
                      'confirmed-enemy-bases 22 'confirmed-enemy-gases 20
                      'confirmed-enemy-workers-killed 80
                      'recent-confirmed-empty-pads 18 'stale-unscouted-pads 20
                      'visible-enemy-army-val-weighted 100000 'visible-unweighted 80000
                      'dt-since-enemy-combat-seen 200 'dt-since-enemy-main-or-nat-seen 210
                      'seen-tech-tier 1.5 'early-aggro-signal 1.9))
  (fixture "negative-values"
           (hash-set* base 'frame 0 'our-workers -10 'our-bases -1
                      'confirmed-enemy-gases -10 'visible-enemy-army-val-weighted -1
                      'seen-tech-tier -0.1 'seen-enemy-upgrades -5
                      'nat-delay-sec -2 'early-aggro-signal -1))))
