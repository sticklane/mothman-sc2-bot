#lang racket/base
(require json rackunit racket/list racket/string
         "../lib/bot-runtime.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/sc2-protobuf-ws.rkt"
         "../sim/squad-trace.rkt")

(define (events out)
  (for/list ([line (in-list (string-split (get-output-string out) "\n"))])
    (string->jsexpr (substring line (string-length "[SCBOT_SQUAD] ")))))
(define (unit id type x hp)
  (hash 'id id 'type type 'x x 'y 40.0 'hp hp 'max-hp hp))
(define big (+ (expt 2 53) 1))
(define home (hash-set* (unit big 'probe 40.0 37) 'hull-hp 20 'shield 17))
(define away (unit 2 'marine 130.0 45))
(define opp (unit 3 'drone 42.0 40))
(define other (unit 4 'zergling 128.0 35))
(define views (list (squad-view 'raid 'commit '(2) #f 130.0 40.0 1.0
                                (sim-verdict 4 1 1 1 0 5 #f 'commit 4))))
(define out (open-output-string))
(define t (make-squad-trace out))
(define observe (squad-observer t))
(define (tick f allies enemies sv defs deaths [reset? #f])
  (observe f reset? (build-frame-perception f allies '() enemies '()) deaths sv defs
           (list (intent-cmd 'tactics 1 'raid '(2 9) 23 'unit 0 0 4 #f #f))
           (list (fairplay-unit-cmd 23 'unit 0 0 4 '(2) #f)) (hasheq 'hold #t)))
(tick 20 (list home away) (list opp other (hash-set (unit 5 'scv 41.0 45) 'snapshot? #t))
      views (list big) '())
(check-true (trace-pending? t))
(define sent '())
(define attack (sc2-raw-unit-command 23 #f 4 '(2) #f))
(define move (sc2-raw-unit-command 16 (sc2-point2d 40.0 39.0) #f (list big) #t))
(define batch (list (sc2-raw-camera-move 40.0 40.0 0.0) #f attack move))
(check-equal? (make-request-action batch #:on-encoded (lambda (a) (set! sent (cons a sent))))
              (make-request-action batch))
(check-equal? (reverse sent) (list (car batch) attack move))
(finish-squad-frame! t (reverse sent) '(1 7 1))
(define raid (first (events out)))
(define defense (second (events out)))
(define (one e key field) (hash-ref (first (hash-ref e key)) field))
(check-equal? (one raid 'proposal 'tags) '(2))
(check-equal? (one raid 'admitted 'target) 4)
(check-equal? (one raid 'wire 'result) 7)
(check-equal? (one defense 'wire 'result) 1)
(check-equal? (one defense 'wire 'point) '(40.0 39.0))
(check-equal? (one defense 'ally 'tag) big)
(check-equal? (one defense 'ally 'hp) 37.0)
(check-equal? (map (lambda (u) (hash-ref u 'tag)) (hash-ref defense 'enemy)) '(3))
(tick 28 (list home away) (list opp) views '() '(4))
(finish-squad-frame! t (list move attack) '(1))
(check-equal? (hash-ref (third (events out)) 'event) "decision")
(check-false (one (third (events out)) 'wire 'result))
(tick 199 (list home away) '() '() '() '())
(check-false (trace-pending? t))
(tick 200 (list home away) '() '() '() '())
(finish-squad-frame! t '() '())
(define closes (drop (events out) 3))
(check-equal? (length closes) 2)
(for ([e (in-list closes)])
  (check-equal? (hash-ref e 'event) "close")
  (check-equal? (hash-ref e 'enemy) '())
  (check-equal? (hash-ref e 'dead) (if (= (hash-ref e 'id) (hash-ref raid 'id)) '(4) '())))
(for ([f '(240 244 20)])
  (tick f (list away) (list other) views '() '() (= f 244))
  (finish-squad-frame! t '() '()))
(check-equal? (map (lambda (e) (hash-ref e 'id)) (drop (events out) 5)) '(3 4 5))

;; Replay the same injected worker breach with and without the observer. The
;; serialized requests must match byte for byte, including camera actions.
(define (breach observer recorder)
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define miners
    (for/list ([i (in-range 16)])
      (hash-set* (unit (+ 100 i) 'drone 36.5 40) 'y (+ 36.5 (* i 0.5)) 'order-ability-id 3666)))
  (define patches
    (for/list ([i (in-range 8)])
      (hash-set* (unit (+ 8000 i) 'mineral-field 34.0 900)
                 'y (+ 36.5 i) 'minerals 1500 'mineral-contents 1500)))
  (for/list ([f (in-range 300 504 4)])
    (define obs
      (hash 'frame f 'race 'Zerg 'enemy-race 'Protoss
            'base-x 40.0 'base-y 40.0 'enemy-x 75.0 'enemy-y 140.0
            'natural-x 60.0 'natural-y 40.0 'mineral-patches patches
            'minerals 40 'gas 0 'supply-used 16 'supply-cap 23
            'ally-buildings (list (hash-set (unit 200 'hatchery 40.0 1500) 'build-progress 1.0))
            'ally-units miners 'dead-unit-tags (if (= f 364) '(300) '())
            'enemy-units
            (for/list ([i (in-range (if (< f 364) 15 0))])
              (hash-set (unit (+ 300 i) 'probe 35.8 40) 'y (+ 38.5 (* i 0.5))))))
    (define res (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t #:observe-squads observer))
    (define actions (fairplay-step-result->sc2-raw-actions (hash-ref res 'fairplay-step-result)))
    (define request (make-request-action actions))
    (when recorder (finish-squad-frame! recorder actions (make-list (length actions) 1)))
    request))
(define log-port (open-output-string))
(define monitor (make-squad-trace log-port))
(check-equal? (breach (squad-observer monitor) monitor) (breach #f #f))
(define records (events log-port))
(check-true (for/or ([e (in-list records)]) (equal? (hash-ref e 'squad #f) "worker-defense")))
(check-true (for/or ([e (in-list records)]) (equal? (hash-ref e 'event) "decision")))
(check-true (for/or ([e (in-list records)]) (equal? (hash-ref e 'dead #f) '(300))))
