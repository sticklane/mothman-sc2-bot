#lang racket/base

(require rackunit racket/list
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/selection-batcher.rkt"
         "../lib/perception/frame-perception.rkt")

(define (unit tag type x y [order 0])
  (hash 'id tag 'tag tag 'type type 'x x 'y y 'hp 80 'max-hp 80
        'build-progress 1.0 'order-ability-id order))

(define (squad [x 81.0])
  (list (unit 1 'stalker 79.5 79.5)
        (unit 2 'stalker 80.0 81.0)
        (unit 3 'zealot x 80.0)))

(define (step sb frame us #:x [x 80.0] #:ab [ability 16] #:priority [priority 2]
              #:source [source 'tactical-squad] #:squad [squad 'main-army]
              #:enemies [enemies '()] #:queue? [queue? #f])
  (define fp (build-frame-perception frame us '() enemies '() #:race 'Protoss))
  (define it
    (make-intent-cmd #:source source #:priority priority
                     #:squad-or-group-id squad #:unit-tags (map (lambda (u) (hash-ref u 'id)) us)
                     #:ability-id ability #:target-kind 'point #:target-x x #:target-y 80.0
                     #:queue? queue?))
  (step-selection-batcher! sb (make-pro-fairplay-profile 'Protoss) fp frame (list it)))

(test-case "A completed group move does not spend another action when its cooldown expires"
  (define sb (make-selection-batcher))
  (check-equal? (length (step sb 100 (squad 92.0))) 1)
  (check-equal? (step sb 144 (squad)) '())
  (check-equal? (selection-batcher-rolling-60s-epm sb 144) 1.0)
  (check-equal? (length (step sb 148 (squad) #:x 81.0)) 1))

(test-case "A siege escort that reached its attack point ignores the deployed tanks' distance"
  (define sb (make-selection-batcher))
  (define escort (list (unit 1 'marine 79.0 80.0) (unit 2 'marauder 82.0 80.5)
                       (unit 3 'siege-tank-sieged 73.0 79.0)))
  (check-equal? (length (step sb 100 escort #:ab 23)) 1)
  (check-equal? (step sb 144 escort #:ab 23) '())
  (check-equal? (length (step sb 148 escort #:ab 23 #:enemies (list (unit 40 'zergling 81.0 79.0)))) 1))

(test-case "Preserve spread, interrupted movement, urgent orders and queued routes"
  (for ([run (list (lambda (sb) (step sb 144 (squad 86.0)))
                   (lambda (sb) (step sb 144 (cons (unit 1 'stalker 80.0 80.0 23) (cdr (squad)))))
                   (lambda (sb) (step sb 144 (squad) #:priority 0))
                   (lambda (sb) (step sb 144 (squad) #:priority 1))
                   (lambda (sb) (step sb 144 (squad) #:queue? #t))
                   (lambda (sb) (step sb 144 (squad) #:ab 23)))])
    (define sb (make-selection-batcher))
    (check-equal? (length (step sb 100 (squad))) 1)
    (check-equal? (length (run sb)) 1)))

(test-case "A standing defense assignment has higher priority even when the base is quiet"
  (define sb (make-selection-batcher))
  (define (defend frame [source 'tactical-viewport])
    (step sb frame (squad) #:source source #:squad 'home-defense #:priority 1))
  (check-equal? (length (defend 100)) 1)
  (check-equal? (defend 144) '())
  (check-equal? (length (defend 148 'urgent-retreat)) 1)
  (check-equal? (length (defend 192 'disengage-retreat)) 1)
  (check-equal? (length (defend 236 'tactical-dodge)) 1)
  (check-equal? (length (defend 360)) 1))

(test-case "The saved action reaches a second fight under a tight rolling budget"
  (define sb (make-selection-batcher))
  (define profile (make-pro-fairplay-profile 'Protoss #:rolling-60s-epm-cap 2.0))
  (define home (list (unit 11 'stalker 50.0 50.0) (unit 12 'stalker 51.0 50.0)))
  (define (dispatch frame group tags x y)
    (define fp (build-frame-perception frame (append (squad) home) '()
                                       (list (unit 40 'oracle 56.0 50.0)) '() #:race 'Protoss))
    (define it
      (make-intent-cmd #:source 'tactical-squad #:priority (if (eq? group 'home-defense) 1 2)
                       #:squad-or-group-id group #:unit-tags tags #:ability-id 23
                       #:target-kind 'point #:target-x x #:target-y y))
    (map fairplay-unit-cmd-unit-tags (step-selection-batcher! sb profile fp frame (list it))))
  (check-equal? (dispatch 100 'main-army '(1 2 3) 80.0 80.0) '((1 2 3)))
  (check-equal? (dispatch 144 'main-army '(1 2 3) 80.0 80.0) '())
  (check-equal? (dispatch 148 'home-defense '(11 12) 56.0 50.0) '((11 12)))
  (check-equal? (dispatch 172 'main-army '(1 2 3) 90.0 80.0) '()))

(test-case "An escape elsewhere does not restart a settled squad"
  (define sb (make-selection-batcher))
  (define fp (build-frame-perception 144 (list* (unit 11 'stalker 50.0 50.0) (unit 12 'stalker 51.0 50.0) (squad))
                                     '() '() '() #:race 'Protoss))
  (check-equal? (length (step sb 100 (squad))) 1)
  (define rally (make-intent-cmd #:source 'tactical-squad #:priority 2
                                 #:squad-or-group-id 'main-army #:unit-tags '(1 2 3)
                                 #:ability-id 16 #:target-kind 'point #:target-x 80.0 #:target-y 80.0))
  (define flee (make-intent-cmd #:source 'urgent-retreat #:priority 1
                                #:squad-or-group-id 'urgent-retreat #:unit-tags '(11 12)
                                #:ability-id 16 #:target-kind 'point #:target-x 38.0 #:target-y 50.0))
  (check-equal? (map fairplay-unit-cmd-unit-tags
                     (step-selection-batcher! sb (make-pro-fairplay-profile 'Protoss) fp 144
                                              (list rally flee)))
                '((11 12))))
