#lang racket/base

(require rackunit
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/squad-micro.rkt")

(define (ship id y #:shield [shield 150] #:x [x 82.0] #:cloak [cloak 0])
  (hash 'id id 'type 'carrier 'hp 300 'max-hp 300 'shield shield 'max-shield 150
        'x x 'y y 'flying #t 'cloak cloak))

(define (pick targets orders #:ability [ability 23] #:wing [wing 'viking-fighter])
  (define allies
    (for/list ([target orders] [id (in-naturals 1)])
      (hash 'id id 'type wing 'hp 100 'max-hp 100 'x 75.0 'y 95.0 'flying #t
            'order-ability-id ability 'order-target-id target)))
  (define fp (build-frame-perception 101 allies '() targets '() #:race 'Terran))
  (define all (fp-grid-query-radius (frame-perception-enemy-all-grid fp) 75.0 95.0 30.0))
  (define entries
    (for/list ([u targets])
      (for/first ([ee (in-list all)] #:when (= (fp-entry-tag ee) (hash-ref u 'id))) ee)))
  (define hit (select-squad-focus-enemy allies entries 75.0 95.0))
  (and hit (fp-entry-tag hit)))

(module+ test
  (define a (ship 51 94.0))
  (define b (ship 52 96.0))
  (test-case "Enemy list order cannot break an ongoing volley between equal targets"
    (for* ([targets (list (list a b) (list b a))]
           [ability '(23 3674)]
           [wing '(viking-fighter corruptor)])
      (check-equal? (pick targets '(52 52 51 52) #:ability ability #:wing wing) 52)
      (check-equal? (pick targets '(51 52 51 51) #:ability ability #:wing wing) 51)))
  (test-case "No active attack preference preserves the existing order"
    (check-equal? (pick (list a b) '(52 52 52 52) #:ability 16) 51)
    (check-equal? (pick (list b a) '(51 52 51 52)) 52)
    (check-equal? (pick (list a b) '(0 0 0 0)) 51))
  (test-case "Release a missing, hidden or distant target and take a better shot"
    (define orders '(52 52 52 52))
    (check-equal? (pick (list a) orders) 51)
    (check-equal? (pick (list (ship 52 96.0 #:cloak 1) a) orders) 51)
    (check-equal? (pick (list (ship 52 96.0 #:x 96.0) a) orders) 51)
    (check-equal? (pick (list b (ship 51 94.0 #:shield 80)) orders) 51))
  (test-case "Equally wounded targets stay focused while a weaker hull takes priority"
    (define damaged (ship 52 96.0 #:shield 70))
    (check-equal? (pick (list (ship 51 94.0 #:shield 70) damaged) '(52 52 52)) 52)
    (check-equal? (pick (list (ship 51 94.0 #:shield 50) damaged) '(52 52 52)) 51)))
