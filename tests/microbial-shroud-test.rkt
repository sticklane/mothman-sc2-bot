#lang racket/base

(require rackunit
         (only-in "../lib/sc2-game-constants.rkt" sc2-spell-cast-range)
         "../lib/sc2-protobuf-ws.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/combat-sim.rkt"
         "../lib/tactics/tactics-types.rkt")

(define (ability id name [mode 'point] [enabled #t] [range 9.0])
  (sc2-ability-data-entry-rich id name enabled 0 mode #f #f #f 0.0 range))

(define (load-abilities! . abilities)
  (register-sc2-response-data! (sc2-data abilities '() '() '() '())))

(define (point-actions)
  (fairplay-step-result->sc2-raw-actions
   (fairplay-step-result #f (list (fairplay-unit-cmd 4111 'point 80.0 84.0 0 '(42) #f)) #f #f)))

(test-case "Resolve a live point spell, never a recharge or a disabled ability"
  (define recharge (ability 4111 "Effect ShieldBatteryRecharge" 'unit #t 6.0))
  (define shroud (ability 4109 "Effect AmorphousArmorcloud"))
  (dynamic-wind
   reset-sc2-live-response-data!
   (lambda ()
     (for ([entries (in-list (list (list recharge shroud) (list shroud)))])
       (apply load-abilities! entries)
       (check-equal? (sc2-spell-cast-range 'microbial-shroud) 9.0)
       (check-equal? (map sc2-raw-unit-command-ability-id (point-actions)) '(4109))
       (check-true (positive? (bytes-length (make-request-action (point-actions))))))
     (for ([entry (in-list (list recharge (ability 4111 "MicrobialShroud" 'unit)
                                 (ability 4109 "MicrobialShroud" 'point #f)))])
       (load-abilities! entry)
       (check-equal? (point-actions) '()))
     (load-abilities! (ability 4111 "Microbial Shroud"))
     (check-equal? (map sc2-raw-unit-command-ability-id (point-actions)) '(4111)))
   reset-sc2-live-response-data!)
  (check-equal? (map sc2-raw-unit-command-ability-id (point-actions)) '(4111)))

(define (group kind n base x)
  (define profile (lookup-sim-unit-profile kind))
  (for/list ([i (in-range n)])
    (hasheq 'id (+ base i) 'tag (+ base i) 'type kind 'unit-type kind
            'hp (sim-unit-profile-max-hp profile) 'shield (sim-unit-profile-max-shield profile)
            'x x 'y (+ 85.0 (* 0.6 i)) 'z 8.0 'build-progress 1.0
            'flying? (sim-unit-profile-flying? profile))))

(define (cover units n)
  (for/list ([u (in-list units)] [i (in-naturals)])
    (if (< i n) (hash-set u 'buff-ids #(297)) u)))

(define hydras (group 'hydralisk 10 1 80.0))
(define fleet (group 'void-ray 6 30 85.0))
(define (trade ours theirs)
  (sim-verdict-trade-ratio (simulate-squad-engagement ours theirs)))

(test-case "Only covered ground units benefit against aircraft, on either side"
  (define protected (cover hydras 10))
  (define before (trade hydras fleet))
  (check-true (< before (trade (cover hydras 5) fleet) (trade protected fleet)))
  (check-true (< (trade fleet protected) (trade fleet hydras)))
  (define marines (group 'marine 16 60 85.0))
  (check-equal? (trade protected marines) (trade hydras marines))
  (check-equal? (trade (cover fleet 6) fleet) (trade fleet fleet))
  (check-equal? (trade hydras fleet) before))

(test-case "Cache identity tracks which ground units have cover and when it expires"
  (define (tags ours)
    (sort (frame-perception-shrouded-tags
           (build-frame-perception 100 ours '() (cover (group 'marine 2 60 85.0) 1) '())) <))
  (check-equal? (tags (cover hydras 1)) '(1 60))
  (check-equal? (tags (cover (reverse hydras) 1)) '(10 60))
  (check-equal? (tags hydras) '(60))
  (check-true (fp-microbial-shroud? (hasheq 'buffs '(microbial-shroud)))))
