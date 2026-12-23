#lang racket/base

(require json
         racket/flonum
         racket/match
         racket/runtime-path
         "../../../lib/neural/owm-state-net.rkt"
         "../../../lib/neural/owm-state-weights.rkt"
         "../../../lib/neural/owm-training-frame.rkt")

(define-runtime-path pro-checkpoints "../../../data/pro_starvation_checkpoints.sexp")
(define-runtime-path world-model "../../../lib/opponent-world-model.rkt")

(define (write-weights)
  (unless (equal? (list OWM-STATE-IN-DIM OWM-STATE-H1-DIM OWM-STATE-H2-DIM OWM-STATE-OUT-DIM)
                  '(32 48 32 12))
    (error 'export-owm "OWM state model dimensions have changed"))
  (void (write-bytes #"MOTHOW01"))
  (for ([tensor (in-list (list OWM-STATE-W-SKIP OWM-STATE-B-OUT OWM-STATE-W1 OWM-STATE-B1
                               OWM-STATE-W2 OWM-STATE-B2 OWM-STATE-W3))]
        [size (in-list '(384 12 1536 48 1536 32 384))])
    (unless (= (flvector-length tensor) size)
      (error 'export-owm "unexpected weight vector length"))
    (for ([v (in-flvector tensor)])
      (void (write-bytes (real->floating-point-bytes v 8 #f))))))

(define (make-case name x
                   #:visible [visible #f] #:unweighted [unweighted #f]
                   #:bases [bases #f] #:gases [gases #f] #:production [production #f]
                   #:scouted? [scouted? #f] #:upgrades [upgrades #f])
  (define pred
    (evaluate-owm-state-net-flvec x
     #:visible-army-val-weighted visible #:visible-army-val-unweighted unweighted
     #:confirmed-bases bases #:confirmed-gases gases #:seen-prod-count production
     #:scouted-enemy-main? scouted? #:seen-upgrades upgrades))
  (hasheq 'name name
          'features (for/list ([v (in-flvector x)]) v)
          'evidence (hasheq 'visible (or visible 'null) 'unweighted (or unweighted 'null)
                            'bases (or bases 'null) 'gases (or gases 'null)
                            'production (or production 'null)
                            'scouted scouted? 'upgrades (or upgrades 'null))
          'logits (for/list ([v (in-flvector (evaluate-owm-state-raw-logits x))]) v)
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

(define (from-record name record)
  (make-case name (owm-training-frame-x record)
             #:visible (owm-training-frame-visible record)
             #:unweighted (owm-training-frame-unweighted record)
             #:bases (owm-training-frame-bases record)
             #:gases (owm-training-frame-gases record)
             #:production (owm-training-frame-production record)
             #:scouted? (owm-training-frame-scouted? record)
             #:upgrades (owm-training-frame-upgrades record)))

;; Matchups, time, and own economy come from actual pro checkpoints. Unknown
;; enemy facts use the existing constructor defaults, without hindsight labels.
(define (pro-cases)
  (define seen (make-hash))
  (call-with-input-file pro-checkpoints
    (lambda (in)
      (for/fold ([cases '()] #:result (reverse cases))
                ([row (in-port read in)])
        (match-define (list 'pro-cp replay player race opponent frame _ _ _ _
                            _ workers bases _ _ _ _ _ _) row)
        (define key (list race opponent (min 2 (quotient frame 5376))))
        (cond
          [(hash-has-key? seen key) cases]
          [else
           (hash-set! seen key #t)
           (define x
             (owm-obs-features->flvector
              (make-owm-obs-features
               #:our-race race #:enemy-race opponent #:frame frame
               #:our-workers workers #:our-bases bases)))
           (cons (make-case (format "~a/p~a/~a/~a" replay player race frame) x) cases)])))))

;; Exercise the exact training frame emitted by the live Racket observation path
;; for an observation followed by fog. These are controlled observations.
(define (observation-cases)
  (define make-model (dynamic-require world-model 'make-opponent-world-model))
  (define step! (dynamic-require world-model 'step-opponent-world-model!))
  (define snapshot (dynamic-require world-model 'owm-belief-telemetry-snapshot))
  (define model (make-model 'Zerg))
  (define (enemy id type [upgrade 0])
    (hash 'id id 'type type 'x 141.0 'y 140.0 'hp 35 'max-hp 35 'build-progress 1.0
          'attack-upgrade-level upgrade))
  (define common
    (hash 'race 'Protoss 'enemy-race 'Zerg 'base-x 40.0 'base-y 40.0
          'enemy-x 140.0 'enemy-y 140.0 'our-workers 48 'our-bases 3
          'our-army-val-weighted 2500.0
          'enemy-buildings (list (enemy 1 'hatchery) (enemy 2 'extractor)
                                 (enemy 3 'baneling-nest))
          'enemy-units (list (enemy 4 'zergling 1) (enemy 5 'roach 2) (enemy 6 'mutalisk 3))))
  (for/list ([frame (in-list '(6720 7168 9408))])
    (define obs
      (if (< frame 7168)
          (hash-set common 'frame frame)
          (hash-set* common 'frame frame 'enemy-buildings '() 'enemy-units '())))
    (step! model obs)
    (define line (hash-ref (snapshot model #f frame) 'net-input-line))
    (from-record (format "Racket OWM observation at ~a" frame) (line->training-frame line))))

(define (boundary-cases)
  (define empty-observations
    (owm-obs-features->flvector
     (make-owm-obs-features #:our-race 'Zerg #:enemy-race 'Terran
                            #:frame 16800 #:confirmed-enemy-bases 0
                            #:confirmed-enemy-gases 0 #:stale-unscouted-pads 0)))
  (list
   (make-case "scouted wiped opponent" empty-observations #:scouted? #t)
   (make-case "scouted production remnant" empty-observations #:scouted? #t #:production 3)
   (make-case "confirmed floors and caps" empty-observations #:scouted? #t
              #:visible 6500.0 #:unweighted 5876.7 #:bases 10 #:gases 15 #:upgrades 12)
   (make-case "normalized vector clipping and padding" (flvector 2.0 -3.0 1.0))
   (make-case "inverse visible-value fallback"
              (owm-obs-features->flvector
               (make-owm-obs-features #:visible-enemy-army-val-weighted 20000.0
                                      #:confirmed-enemy-bases 5 #:confirmed-enemy-gases 7
                                      #:seen-enemy-upgrades 4)))))

(match (vector->list (current-command-line-arguments))
  [(list "weights") (write-weights)]
  [(list "fixtures") (write-json (append (pro-cases) (observation-cases) (boundary-cases)))]
  [_ (error 'export-owm "expected weights or fixtures")])
