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

(test-case "A remote evacuation gets a selection window during Nova flight"
  (define miners (range 100 118))
  (define actors
    (cons (hasheq 'id 42 'type 'disruptor-phased 'x 30.0 'y 110.0 'hp 1 'max-hp 1)
          (for/list ([tag miners])
            (hasheq 'id tag 'type 'probe 'x 91.0 'y 40.0 'order-ability-id 298))))
  (define (trial region urgent? score [mode #f] #:slot-at [slot-at #f] #:repeat-first? [repeat-first? #f])
    (define profile
      (if slot-at (make-pro-fairplay-profile 'Protoss #:rolling-60s-epm-cap 2)
          (make-pro-fairplay-profile 'Protoss)))
    (define ctrl
      (make-human-attention-controller #:initial-cam-x 30.0 #:initial-cam-y 110.0
                                       #:profile profile))
    ;; Place an earlier order in the rolling window so the second
    ;; selection must wait for it to expire.
    (when slot-at
      (define frame (- slot-at FAIRPLAY-LOOPS-PER-MIN))
      (define probe (hasheq 'id 80 'type 'probe 'x 30.0 'y 110.0 'hp 20))
      (define result
        (step-human-attention-controller!
         ctrl (build-frame-perception frame (list probe) '() '() '() #:race 'Protoss) frame
         (list (make-intent-cmd #:source 'macro-scout #:priority 0 #:squad-or-group-id 'worker-scout
                                #:unit-tags '(80) #:ability-id 16 #:target-kind 'point
                                #:target-x 35.0 #:target-y 110.0)) '()))
      (check-equal? (length (fairplay-step-result-wire-unit-commands result)) 1))
    (define moved '())
    (define sent '())
    (for ([frame (in-range 1600 1648 4)])
      (define fp (build-frame-perception frame actors '() '() '() #:race 'Protoss))
      (define group
        (cond [(not mode) miners]
              [(null? sent) (take miners 14)]
              [else (drop miners 14)]))
      (define orders
        (if (and (pair? moved)
                 (or (null? sent) (eq? mode 'repeat)
                     (and (eq? mode 'split) (null? (cdr sent)))))
            (list (make-intent-cmd #:source 'macro-scout #:priority 0
                                   #:squad-or-group-id (if (null? sent) 'raid-evac-52 'raid-evac-52-split)
                                   #:unit-tags group #:ability-id 16 #:target-kind 'point
                                   #:target-x (if (null? sent) 65.0 115.0) #:target-y 42.0))
            '()))
      (define response
        (step-human-attention-controller!
         ctrl fp frame
         (if (and repeat-first? (pair? sent) (pair? orders))
             (cons (make-intent-cmd #:source 'macro-scout #:priority 0 #:squad-or-group-id 'raid-evac-52
                                    #:unit-tags (take miners 14) #:ability-id 16 #:target-kind 'point
                                    #:target-x 65.0 #:target-y 42.0) orders)
             orders)
         (list (camera-bid 'nova-ball 30.0 110.0 0.99 #t 50)
               (camera-bid region 91.0 40.0 score urgent? 16))))
      (define fb (fairplay-step-result-feedback response))
      (when (fairplay-step-result-wire-camera-action response)
        (set! moved (cons (list frame (attention-feedback-focused-region-id fb)) moved)))
      (for ([cmd (fairplay-step-result-wire-unit-commands response)])
        (check-equal? (sort (fairplay-unit-cmd-unit-tags cmd) <) group)
        (set! sent (cons frame sent))))
    (list (reverse moved) sent))
  (check-equal? (trial 'raid-evac #t 1.24) '(((1608 raid-evac) (1616 nova-ball)) (1612)))
  (check-equal? (trial 'raid-evac #t 1.24 'split)
                '(((1608 raid-evac) (1620 nova-ball)) (1616 1612)))
  (check-equal? (trial 'raid-evac #t 1.24 'split #:slot-at 1624)
                '(((1608 raid-evac) (1628 nova-ball)) (1624 1612)))
  (check-equal? (trial 'raid-evac #t 1.24 'split #:slot-at 1624 #:repeat-first? #t)
                '(((1608 raid-evac) (1628 nova-ball)) (1624 1612)))
  (check-equal? (trial 'raid-evac #t 1.24 'split #:slot-at 1628)
                '(((1608 raid-evac) (1624 nova-ball)) (1612)))
  ;; Even a stale request must yield once the original visit expires.
  (check-equal? (car (trial 'raid-evac #t 1.24 'repeat))
                '((1608 raid-evac) (1624 nova-ball)))
  (check-equal? (trial 'raid-evac #f 1.24) '(() ()))
  (check-equal? (trial 'raid-evac #t 0.50) '(() ()))
  (check-equal? (trial 'home-defense #t 1.24) '(() ())))
