#lang racket/base

(require racket/list racket/port racket/runtime-path racket/system
         "../../lib/fairplay/human-attention-controller.rkt"
         "../../lib/tactics/squad-micro.rkt"
         "../../lib/tactics/squad-registry.rkt"
         (only-in "../../lib/tactics/tactics-types.rkt" tactical-command-batch))

(define-runtime-path here ".")
(define out (open-output-string))
(parameterize ([current-directory here] [current-output-port out])
  (unless (system* (find-executable-path "lean") "-DwarningAsError=true" "--run" "Minimap.lean")
    (error 'minimap "~a" (get-output-string out))))
(define expected (port->list read (open-input-string (get-output-string out))))

(define (attack x y)
  (tactical-command-batch 'home-defense 'control-group #f 'batch-attack-pos
                          'attack '(100 101) 0 x y #f))

(define (result cmds) (fairplay-step-result #f cmds #f #f))

(define (matches n)
  (define (b bit) (bitwise-bit-set? n bit))
  ;; In each axis, an aligned proposal can match both representations.
  (define (axis raw snapped exact? grid?)
    (values (if (and exact? grid?) snapped raw)
            (cond [grid? snapped] [exact? raw] [else 0.0])))
  (define-values (x cx) (axis 40.0 39.0 (b 4) (b 6)))
  (define-values (y cy) (axis 50.0 51.0 (b 5) (b 7)))
  (define cmd
    (fairplay-unit-cmd (if (b 1) 23 16) (if (b 2) 'point 'unit) cx cy (if (b 2) 0 900)
                       (if (b 0) '(101 102) '(102)) (not (b 3))))
  (squad-click-sent? (result (list cmd)) (attack x y)))

(define actual (for/list ([n (in-range 256)]) (list n (if (matches n) 1 0))))
(unless (equal? actual expected)
  (error 'minimap "different (inputs sent) rows ~a" (remove* expected actual)))

;; Reach the private planner hooks only in this checker. Keep the live
;; interface scoped to collecting and settling one frame of proposals.
(define-runtime-path micro "../../lib/tactics/squad-micro.rkt")
(define-values (reserve! routes)
  (parameterize ([current-namespace (module->namespace micro)])
    (values (eval 'reserve-click!)
            (eval 'SQUAD-SHIFT-QUEUE-ROUTE-TABLE))))
(define (state sq)
  (list (squad-record-last-offscreen-frame sq)
        (squad-record-last-offscreen-x sq) (squad-record-last-offscreen-y sq)
        (hash-ref routes sq #f)))
(for* ([initial? '(#f #t)] [mask (in-range 8)])
  (define sq (hash-ref (squad-registry-squads (make-squad-registry)) 'home-defense))
  (when initial? (hash-set! routes sq (vector '((1 . 2)) 10)))
  (define keep (state sq))
  (define pending (make-hasheq))
  (define cmds '())
  (parameterize ([current-squad-clicks pending])
    (for ([i (in-range 3)])
      (define x (+ 40.0 (* i 6)))
      (reserve! sq 16 (attack x 50.0) #:keep-point? (= i 1))
      (if (= i 1)
          (hash-remove! routes sq)
          (hash-set! routes sq (vector (list (cons x 50.0)) 16)))
      (when (bitwise-bit-set? mask i)
        (set! keep (state sq))
        (set! cmds (cons (fairplay-unit-cmd 23 'point x 50.0 0 '(100) #f) cmds)))))
  (settle-squad-clicks! pending (lambda (b) (squad-click-sent? (result cmds) b)))
  (unless (and (hash-empty? pending) (equal? (state sq) keep))
    (error 'minimap "route ~a mask ~a expected ~a got ~a" initial? mask keep (state sq))))
(displayln "Minimap contracts, 256 receipt cases and 16 planner histories passed.")
