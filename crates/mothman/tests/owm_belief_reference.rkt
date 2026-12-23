#lang racket/base

(require json racket/list racket/match racket/runtime-path)

(define-runtime-path source "../../../lib/opponent-world-model.rkt")
(define-runtime-path network "../../../lib/neural/owm-state-net.rkt")

;; Execute these definitions from the production step inside a closure whose
;; free variables are the causal analytic inputs supplied to both versions.
(define bindings
  '(neg-scout-anchor-age-f neg-scout-anchor-wt neg-scout-net-cap-b owm-net-pred
    net-blend heavy-180s-wk-wipe? cum-massive-wk-wipe? wipe-confirmed? analytic-est-bases-0
    max-ring-bel-bases allow-neural-base-blend? final-estimated-enemy-bases max-final-gases
    analytic-est-gases-0 allow-neural-gas-blend? final-estimated-enemy-gases
    neg-scout-worker-ceiling conf-base-cnt-w total-bel-bases-w unscouted-worker-bases
    post-wipe-worker-ceiling eff-worker-ceiling final-owm-net-pred
    base-sweep-wipe-trust recent-kill-wipe-trust cum-attrition-wipe-trust
    post-wipe-net-trust eff-wipe-trust final-est-workers worker-rate-scale final-est-min-rate
    final-est-gas-rate fresh-wipe-deduct-val clamp-net-by-prod-window? net-unseen-headroom-w
    net-unseen-w net-p50-target-val net-vs-analytic-target-val blended-net-army-val
    post-wipe-analytic-val-floor believed-total-army-val post-wipe-analytic-sup-floor
    believed-total-army-sup
    sup-headroom-unweighted t1-rush-unseen-cap-unw analytic-army-val-unweighted
    fresh-wipe-deduct-unw net-unseen-headroom-unw net-unseen-unw net-unw-target
    net-vs-analytic-unw-target blended-net-unw post-wipe-analytic-unw-floor
    believed-army-val-unweighted owm-upgrades-list))

(define module-source
  (call-with-input-file source
    (lambda (input)
      (parameterize ([read-accept-reader #t])
        (syntax->datum (read-syntax source input))))))

(define step-body
  (for/first ([form (in-list (cdr (fourth module-source)))]
              #:when (match form
                       [(list 'define (list 'step-opponent-world-model! _ _) _ ...) #t]
                       [_ #f]))
    (cddr form)))
(define selected
  (for/list ([name (in-list bindings)])
    (or (for/first ([form (in-list step-body)]
                    #:when (match form
                             [(list 'define (== name) _) #t]
                             [_ #f]))
          form)
        (error 'reference "missing production binding ~a" name))))

(define ns (make-base-namespace))
(parameterize ([current-namespace ns])
  (namespace-require 'racket/math)
  (namespace-require 'racket/list)
  (namespace-require `(file ,(path->string network))))

(define (reference row)
  (define values (hash-ref row 'inputs))
  (define priors (hash-ref row 'prediction))
  (define parameters
    (append
     (for/list ([(key val) (in-hash values)])
       (list key (list 'quote (if (eq? key 'erace) (string->symbol val) val))))
     '((OWM-HEAVY-WIPE-WK-MIN 25)
       (OWM-CUM-WIPE-WK-MIN 40)
       (OWM-NEG-SCOUT-FRESH-FRAMES 2016)
       (combat-unit-counts-ht #hasheq())
       (unupg-seen-ht #hasheq()))))
  (parameterize ([current-namespace ns])
    (eval
     `(let* (,@parameters
             (f-sec (/ (exact->inexact frame) 22.4))
             (confirmed-enemy-base-pts (make-list confirmed-position-count #f))
             (base-owm-upgrades-list (make-list analytic-upgrade-count 'upgrade))
             (raw-owm-net-pred
              (owm-state-prediction ,@priors #hasheq())))
         (define (pad-belief-entry-last-cleared-frame clearance) clearance)
         ;; The symbol resolver is downstream of the numerical target.
         (define (augment-owm-upgrades-from-net base target . context) (make-list target 'upgrade))
         ,@selected
         (list final-est-workers final-estimated-enemy-bases final-estimated-enemy-gases
               final-est-min-rate final-est-gas-rate believed-total-army-val
               believed-army-val-unweighted believed-total-army-sup net-blend
               post-wipe-net-trust wipe-confirmed? eff-worker-ceiling (length owm-upgrades-list)
               (owm-state-prediction-workers final-owm-net-pred)
               (owm-state-prediction-bases final-owm-net-pred)
               (owm-state-prediction-gases final-owm-net-pred))))))

(write-json (map reference (read-json)))
