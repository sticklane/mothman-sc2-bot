#lang racket/base
;; Record the exact normalized input and decoder context before belief blending.
;; The replay supplies labels later. Only the telemetry path serializes a frame.
(require racket/flonum racket/list racket/math racket/string
         (only-in "owm-state-net.rkt" OWM-OBS-FEATURE-DIM))
(provide (struct-out owm-training-frame) training-frame->line line->training-frame)

(struct owm-training-frame
  (frame x visible unweighted bases gases production scouted? upgrades retained contact-age)
  #:transparent)

(define (training-frame->line r)
  (define values
    (append (list (owm-training-frame-visible r)
                  (owm-training-frame-unweighted r)
                  (owm-training-frame-bases r)
                  (owm-training-frame-gases r)
                  (owm-training-frame-production r)
                  (if (owm-training-frame-scouted? r) 1 0)
                  (owm-training-frame-upgrades r)
                  (owm-training-frame-retained r)
                  (owm-training-frame-contact-age r))
            (for/list ([v (in-flvector (owm-training-frame-x r))]) v)))
  ;; v2 uses distinct observed upgrades without feeding predictions back.
  (format "[SCBOT_OWM_INPUT] v=2 f=~a ~a" (owm-training-frame-frame r)
          (string-join (map number->string values) ",")))

(define (line->training-frame line)
  (define m (regexp-match #px"^\\[SCBOT_OWM_INPUT\\] v=[12] f=(\\d+) ([^ ]+)$" line))
  (define nums (and m (map string->number (string-split (caddr m) "," #:trim? #f))))
  (unless (and nums (= (length nums) (+ 9 OWM-OBS-FEATURE-DIM))
               (andmap rational? nums)
               (andmap (lambda (n) (rational? (exact->inexact n))) nums)
               (andmap (lambda (n) (>= n 0)) (take nums 9))
               (memv (list-ref nums 5) '(0 1)))
    (error 'line->training-frame "Invalid opponent model observation"))
  (define v (map exact->inexact nums))
  (owm-training-frame (string->number (cadr m)) (apply flvector (drop v 9))
                      (list-ref v 0) (list-ref v 1) (list-ref v 2) (list-ref v 3)
                      (list-ref v 4) (= (list-ref v 5) 1) (list-ref v 6)
                      (list-ref v 7) (list-ref v 8)))
