#lang racket/base

(require rackunit
         (only-in "../lib/sc2-protobuf-ws.rkt" compute-ground-bfs-distances sc2-image-grid)
         "../lib/perception/worker-route.rkt"
         "../lib/tactics/worker-escape.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/plan/worker-saturation-policy.rkt")

;; The runtime always supplies a nearest base tag, even after the local
;; town hall falls. Exercise ordinary fill and both low gas retry paths.
(define (orders race #:hall [hall 'ready] #:threat [threat #f]
                #:gas-threat [gas-threat #f] #:enemy [enemy #f] #:other? [other? #f]
                #:other-threat [other-threat #f] #:home [home #f]
                #:from [from 'home] #:times [times '(10000)] #:state [st (make-worker-sat-state)])
  (define-values (worker base gas)
    (case race
      [(Protoss) (values 'probe 'nexus 'assimilator)]
      [(Terran) (values 'scv 'command-center 'refinery)]
      [(Zerg) (values 'drone 'hatchery 'extractor)]))
  (define bases
    (cons (sat-base-info 1 base 40.0 40.0 #t #f 16 16 #f '(501))
          (if (eq? hall 'lost) '()
              (list (sat-base-info 2 base 90.0 40.0 (not (eq? hall 'building))
                                   (eq? hall 'flying) 0 16 threat '(502))))))
  (define gas-sites
    (cons (sat-gas-info 101 gas 90.0 46.0 #t 1200 0 3 (if (eq? hall 'lost) 1 2) gas-threat)
          (if other? (list (sat-gas-info 102 gas 40.0 46.0 #t 1200 0 3 1 other-threat)) '())))
  (define ws
    (for/list ([n (in-range 16)])
      (define local? (or (eq? from 'gas) (and (eq? from 'split) (< n 2))))
      (sat-worker-info (+ 200 n) worker (if local? 94.0 36.0) 40.0 3666
                       (cond [(eq? from 'gas) 101] [local? 502] [else 501]) #f #f #f #f)))
  (for/fold ([last '()]) ([frame (in-list times)])
    (define fp (build-frame-perception frame '() '() (if enemy (list enemy) '()) '() #:race race))
    (define dirs
      (evaluate-worker-saturation-policy!
       st #:perception fp #:our-ground-bfs home #:closed-loop? #t #:loop frame #:race race
       #:minerals 400 #:gas 0 #:desired-gas-workers 3 #:workers ws #:bases bases
       #:gas-buildings gas-sites
       #:minerals-fields (list (sat-mineral-info 501 35.0 40.0 1500 1 #t)
                               (sat-mineral-info 502 95.0 40.0 1500 2 #t))))
    (for*/list ([d (in-list dirs)] #:when (eq? 'harvest-gather (sat-directive-kind d))
                [id (in-list (sat-directive-unit-tags d))])
      (cons id (sat-directive-target-tag d)))))

(define (sent rows target)
  (for/list ([r (in-list rows)] #:when (= (cdr r) target)) (car r)))

(define marine (hash 'id 300 'type 'marine 'x 65.0 'y 43.0 'hp 45 'max-hp 45))
(for ([race '(Protoss Terran Zerg)])
  (test-case (format "~a keeps a safe gas line productive" race)
    (check-equal? (length (sent (orders race) 101)) 3)
    (check-equal? (length (sent (orders race #:threat #t) 101)) 3))
  (for ([times '((10000) (10000 10181) (10000 10301))])
    (test-case (format "~a skips a lost expansion or blocked route at ~a" race times)
      (check-equal? (sent (orders race #:hall 'lost #:times times) 101) '())
      (check-equal? (sent (orders race #:enemy marine #:times times) 101) '())))
  (test-case (format "~a can staff a different gas site" race)
    (check-equal? (length (sent (orders race #:enemy marine #:other? #t) 102)) 3)
    (check-equal? (length (sent (orders race #:hall 'lost #:other? #t) 102)) 3))
  (test-case (format "~a only sends workers with a clear route" race)
    (check-equal? (sort (sent (orders race #:enemy marine #:from 'split) 101) <) '(200 201)))
  (test-case (format "~a diverts existing gas miners after a base falls" race)
    (check-not-equal? (sent (orders race #:hall 'lost #:from 'gas) 501) '())))

(test-case "A lifted or unfinished return point cannot service a gas building"
  (check-equal? (sent (orders 'Terran #:hall 'flying) 101) '())
  (check-equal? (sent (orders 'Protoss #:hall 'building) 101) '()))
(test-case "Even an emergency cannot staff a lethal site"
  (check-equal? (sent (orders 'Protoss #:gas-threat 6000.0) 101) '())
  (check-equal? (sent (orders 'Protoss #:threat 'lethal) 101) '()))
(test-case "When local gas is camped, preserve the emergency alternative only with a clear route"
  (define (emergency enemy)
    (orders 'Zerg #:other? #t #:other-threat 6000.0 #:hall 'lost #:enemy enemy))
  (check-equal? (length (sent (emergency #f) 101)) 3)
  (check-equal? (sent (emergency marine) 101) '())
  (check-equal? (sent (emergency marine) 102) '()))
(test-case "A rejected route leaves no cooldown when the path clears"
  (define st (make-worker-sat-state))
  (check-equal? (sent (orders 'Protoss #:state st #:enemy marine) 101) '())
  (check-equal? (length (sent (orders 'Protoss #:state st #:times '(10008)) 101)) 3))

;; The wire stamps the neutral geyser's 3x3 pad into the ground grid.
;; It stays blocked after the gas building finishes.
(define (gas-terrain radius)
  (define cells (make-bytes (* 128 128) 1))
  (for* ([x (in-range (- 90 radius) (+ 91 radius))]
         [y (in-range (- 46 radius) (+ 47 radius))])
    (bytes-set! cells (+ x (* y 128)) 0))
  (compute-ground-bfs-distances (sc2-image-grid 8 128 128 cells #f #f) 40.0 40.0))
(define pad (gas-terrain 1))
(define sealed (gas-terrain 2))
(for ([race '(Protoss Terran Zerg)])
  (test-case (format "~a staffs a geyser only through a connected, safe perimeter" race)
    (check-equal? (length (sent (orders race #:home pad) 101)) 3)
    (check-equal? (sent (orders race #:home sealed) 101) '())
    (check-equal? (sent (orders race #:home pad #:enemy marine) 101) '())
    (define (remote home)
      (sent (orders race #:home home #:hall 'lost #:other? #t #:other-threat 6000.0) 101))
    (check-equal? (length (remote pad)) 3)
    (check-equal? (remote sealed) '())))

(test-case "A geyser approach cannot make a blocked ordinary destination reachable"
  (define fp (build-frame-perception 10000 '() '() '() '()))
  (define route-blocked? (make-worker-route-check fp pad))
  (define choose (make-builder-selector fp pad 40.0 40.0 (lambda (_) #f)))
  (define workers (list (hash 'id 200 'x 36.0 'y 40.0 'hp 40)))
  (check-true (route-blocked? 36.0 40.0 90.0 46.0))
  (check-false (route-blocked? 90.0 46.0 36.0 40.0 #:gas-end 'source))
  (check-true (route-blocked? 90.0 46.0 36.0 40.0))
  (check-equal? (choose workers 90.0 46.0 'geyser) (car workers))
  (check-false (choose workers 90.0 46.0 'construction)))

(for ([race '(Protoss Terran Zerg)] [worker '(probe scv drone)]
      [hall '(nexus command-center hatchery)] [gas '(assimilator refinery extractor)]
      [ability '(298 295 1183)])
  (test-case (format "~a interrupts a gas transfer when a patrol reaches the crossing" race)
    (define (unit id type x y)
      (hash 'id id 'type type 'x x 'y y 'hp 40 'build-progress 1.0))
    (define halls (list (unit 10 hall 40.0 40.0) (unit 11 hall 90.0 40.0)))
    (define building (unit 20 gas 90.0 46.0))
    (define crossing
      (hash-set* (unit 30 worker 62.0 46.0) 'order-ability-id ability 'order-target-id 20))
    (define miners
      (list crossing (hash-set* crossing 'id 31 'x 88.0)
            (hash-set* crossing 'id 32 'order-target-id 11)))
    (define guard (unit 50 'reaper 71.0 46.0))
    (define (dispatch enemies [site building])
      (define fp (build-frame-perception 8500 miners (cons site halls) enemies null #:race race))
      (worker-escapes fp (hash 'our-ground-bfs pad) miners null (hasheqv) (lambda (_) #t)
                      (hasheqv) #:halls halls))
    (check-true (hash-empty? (dispatch null)))
    (define escapes (dispatch (list guard)))
    (check-equal? (hash-keys escapes) '(30))
    (check-true (< (car (hash-ref escapes 30)) 62.0))
    (check-true (hash-empty? (dispatch (list (hash-set guard 'y 60.0)))))
    (check-true (hash-empty? (dispatch (list guard) (hash-set building 'build-progress 0.5))))
    (check-true (hash-empty? (dispatch null)))))
