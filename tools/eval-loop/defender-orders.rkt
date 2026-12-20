#lang racket/base

;; Run with racket -S REPO so both revisions use this same driver.
;; Probe Layer 4 on a fixed observation with a fresh order budget. This
;; holds the camera and assignment constant across builds. It does not
;; reproduce the live controller's history or simulate the next frame.
(require json racket/file racket/list
         (lib "sc2-protobuf-ws.rkt" "lib")
         (lib "perception/frame-perception.rkt" "lib")
         (lib "fairplay/fairplay-types.rkt" "lib")
         (lib "tactics/tactics-types.rkt" "lib")
         (lib "tactics/squad-registry.rkt" "lib")
         (lib "tactics/squad-abilities.rkt" "lib")
         (lib "tactics/squad-micro.rkt" "lib")
         (lib "tactics/order-ledger.rkt" "lib"))

(define (probe o fp frame kind)
  (define group
    (for/list ([u (in-list (hash-ref o 'ally-units))]
               #:when (eq? (hash-ref u 'type) kind))
      u))
  (cond
    [(null? group) '()]
    [else
     (define tags (map (lambda (u) (hash-ref u 'id)) group))
     (define (center key)
       (/ (for/sum ([u (in-list group)]) (hash-ref u key)) (length group)))
     (define x (center 'x))
     (define y (center 'y))
     (define reg (make-squad-registry))
     (define sid 'home-defense)
     (for ([tag (in-list tags)]) (hash-set! (squad-registry-tag-owner reg) tag sid))
     (define sq (hash-ref (squad-registry-squads reg) sid))
     (set-squad-record-state! sq 'commit)
     (set-squad-record-state-entered-frame! sq 0)
     (set-squad-record-objective-x! sq x)
     (set-squad-record-objective-y! sq y)
     (define orders
       (step-squad-micro!
        reg (make-squad-ability-state) fp
        (list (squad-view sid 'commit tags #f x y (exact->inexact (length tags)) #f))
        (make-default-fairplay-tactical-budget
         #:frame frame #:cam-x x #:cam-y y #:camera-fixated? #t
         #:focused-squad-id sid #:max-onscreen-batches 2 #:max-offscreen-batches 0)
        (make-order-ledger)))
     (for/list ([u (in-list group)])
       (define tag (hash-ref u 'id))
       (define actions
         (for/list ([b (in-list orders)] #:when (memv tag (tactical-command-batch-unit-tags b)))
           (list (symbol->string (tactical-command-batch-kind b))
                 (tactical-command-batch-target-tag b)
                 (tactical-command-batch-target-x b) (tactical-command-batch-target-y b))))
       (hasheq 'tag tag 'hp (fp-unit-total-hp u)
               'cooldown (hash-ref u 'weapon-cooldown-frames #f)
               'observed (hash-ref u 'order-ability-id 0)
               'actions actions))]))

(define (review path kind)
  (define (read-response name)
    (decode-sc2-response (file->bytes (build-path path name))))
  (define info (sc2-response-game-info (read-response "info.pb")))
  (define ticks
    (sort (filter-map (lambda (f)
                        (define m (regexp-match #rx"^([0-9]+)[.]pb$" (path->string f)))
                        (and m (string->number (cadr m))))
                      (directory-list path)) <))
  (unless (pair? ticks) (error 'review "no samples in ~a" path))
  (define previous #f)
  (for ([tick (in-list ticks)])
    (define obs (sc2-response-observation (read-response (format "~a.pb" tick))))
    (unless (and (= tick (sc2-observation-game-loop obs))
                 (= 1 (sc2-player-common-player-id (sc2-observation-player-common obs))))
      (error 'review "need matching defender frame at ~a" tick))
    (define o (sc2-observation->runtime-obs-hash obs #:game-info info #:our-player-id 1))
    (define fp
      (build-frame-perception tick (hash-ref o 'ally-units) (hash-ref o 'ally-buildings)
                              (hash-ref o 'enemy-units) (hash-ref o 'enemy-buildings)
                              #:map-grids (hash-ref o 'map-grids #f)
                              #:previous previous))
    (set! previous fp)
    (write-json (hasheq 'folder path 'tick tick 'units (probe o fp tick kind)))
    (newline)))

(module+ main
  (define args (vector->list (current-command-line-arguments)))
  (unless (>= (length args) 2)
    (error 'defender-orders "expected UNIT-SYMBOL WIRE-DIRECTORY ..."))
  (for ([dir (in-list (cdr args))]) (review dir (string->symbol (car args)))))
