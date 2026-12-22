#lang racket/base

(require rackunit
         racket/list
         (only-in "../lib/tactics/tactics-types.rkt" tactical-command-batch)
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/perception/frame-perception.rkt")

(test-case "A withheld minimap evacuation can use the first free command slot"
  (define profile (make-pro-fairplay-profile 'Protoss #:rolling-60s-epm-cap 2))
  (define ctrl (make-human-attention-controller #:initial-cam-x 90.0 #:initial-cam-y 172.0
                                                #:profile profile))
  (define miners (range 100 117))
  (define actors
    (for/list ([tag (append '(98 99) miners)])
      (hasheq 'id tag 'type 'probe 'x 93.0 'y 171.0 'order-ability-id 298)))
  (define (move frame group tags x)
    (define fp (build-frame-perception frame actors '() '() '() #:race 'Protoss))
    (define request
      (make-intent-cmd #:source 'macro-scout #:priority 0 #:squad-or-group-id group
                       #:unit-tags tags #:ability-id 16 #:target-kind 'point
                       #:target-x x #:target-y 171.0))
    (define result
      (step-human-attention-controller!
       ctrl fp frame (list request) (list (camera-bid 'raid-evac 90.0 172.0 1.24 #t 8))))
    (for/list ([cmd (in-list (fairplay-step-result-wire-unit-commands result))])
      (list (fairplay-unit-cmd-ability-id cmd) (fairplay-unit-cmd-unit-tags cmd)
            (fairplay-unit-cmd-target-x cmd))))
  ;; Fill the window. Each of the next two steps after the rejected
  ;; request will free one slot, so budget alone cannot explain a delay.
  (check-equal? (move 100 'first '(98) 84.0) '((16 (98) 84.0)))
  (check-equal? (move 104 'second '(99) 86.0) '((16 (99) 86.0)))
  (define ready (+ 100 FAIRPLAY-LOOPS-PER-MIN))
  (define (evacuate frame x) (move frame 'raid-evac-42 miners x))
  (check-equal? (evacuate (- ready 4) 72.0) '())
  (check-equal? (evacuate ready 72.0) (list (list 16 miners 72.0)))
  ;; Switch to another off-screen target so command dedup cannot mask
  ;; an absent cooldown. The rejected proposal must not start it early.
  (define next (+ ready (fairplay-profile-minimap-cmd-cd-loops profile)))
  (check-equal? (evacuate (+ ready 4) 54.0) '())
  (check-equal? (evacuate (- next 4) 54.0) '())
  (check-equal? (evacuate next 54.0) (list (list 16 miners 54.0))))

(test-case "Only a dispatched point order for a squad member spends its click"
  (define (attack tags)
    (tactical-command-batch 'home-defense 'control-group #f 'batch-attack-pos
                            'attack tags 0 40.0 50.0 #f))
  (define (click x y tags [queued? #f])
    (fairplay-unit-cmd 23 'point x y 0 tags queued?))
  (define (sent? batch . cmds)
    (squad-click-sent? (fairplay-step-result #f cmds #f #f) batch))
  (define batch (attack '(100 101)))
  (define unrelated (click 40.0 50.0 '(102)))
  (check-false (sent? batch))
  (check-false (sent? batch unrelated))
  (check-false (sent? batch (click 39.0 50.0 '(100))))
  (check-false (sent? batch (click 39.0 51.0 '(101) #t)))
  (check-false (sent? (attack '()) unrelated))
  (check-true (sent? batch (click 40.0 50.0 '(100 101))))
  (check-true (sent? batch unrelated (click 39.0 51.0 '(101 102)))))
