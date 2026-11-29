#lang racket/base

;; =============================================================================
;; `lib/plan/terran-addon-swap.rkt`
;; Pro Terran Production Building Lift-Off & Add-On Swapping Coordination:
;;   - 448-loop (`20.0s`) per-building relift cooldown
;;   - 1-to-1 add-on claim lock & donor offset landing pad tracking
;;   - 18-tile enemy threat abort guard
;; =============================================================================

(require racket/match
         racket/list
         racket/math
         "../sc2-common.rkt"
         "../sc2-game-constants.rkt"
         "../sc2-placement.rkt")

(provide
 SC2-TERRAN-ADDON-RELIFT-COOLDOWN-FRAMES
 SC2-TERRAN-WALL-RAX-PROTECT-UNTIL-FRAME
 SC2-TERRAN-MIN-READINESS-SWAP-FRAME
 reset-terran-addon-swap-locks!
 terran-wall-barracks-lift-allowed?
 plan-terran-addon-swap)

(define SC2-TERRAN-WALL-RAX-PROTECT-UNTIL-FRAME 6720)
(define SC2-TERRAN-MIN-READINESS-SWAP-FRAME (SC2-SECONDS->FRAMES 135.0))

;; Module-level anti-thrash state for Terran add-on swaps:
;; - `TERRAN-RELIFT-COOLDOWN-UNTIL`: `bldg-tag -> cooldown-until-frame` (`448` loops = `20.0s`)
;; - `TERRAN-DONOR-OFFSET-PAD`: `donor-tag -> (list issued-frame expires-frame pad-x pad-y donated-ax donated-ay)`
;; - `TERRAN-ADDON-CLAIM-LOCK`: `addon-key -> (list claimer-tag issued-frame expires-frame)`
(define SC2-TERRAN-ADDON-RELIFT-COOLDOWN-FRAMES 448)
(define TERRAN-RELIFT-COOLDOWN-UNTIL (make-hasheqv))
(define TERRAN-DONOR-OFFSET-PAD      (make-hasheqv))
(define TERRAN-ADDON-CLAIM-LOCK      (make-hasheqv))

(define (reset-terran-addon-swap-locks!)
  (hash-clear! TERRAN-RELIFT-COOLDOWN-UNTIL)
  (hash-clear! TERRAN-DONOR-OFFSET-PAD)
  (hash-clear! TERRAN-ADDON-CLAIM-LOCK))
(define LAST-TERRAN-SWAP-OBS-FRAME   (box -1))
(define TERRAN-SWAP-NONCOMBAT-CACHE  (make-hasheq))
(define TERRAN-ADDON-SYMS
  '(barracks-techlab barracks-tech-lab barracks-reactor
    factory-techlab factory-tech-lab factory-reactor
    starport-techlab starport-tech-lab starport-reactor
    tech-lab techlab reactor))

(define (fast-terran-swap-noncombat? et)
  (let ([v (hash-ref TERRAN-SWAP-NONCOMBAT-CACHE et 'miss)])
    (if (eq? v 'miss)
        (let ([res (or (sc2-non-combat-or-summon-sym? et)
                       (and (memq et '(larva egg drone probe scv drone-burrowed)) #t))])
          (hash-set! TERRAN-SWAP-NONCOMBAT-CACHE et res)
          res)
        v)))

(define (dist2d-sq x1 y1 x2 y2)
  (define dx (- x1 x2))
  (define dy (- y1 y2))
  (+ (* dx dx) (* dy dy)))

(define (bldg-complete? b)
  (>= (hash-ref b 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS))

(define (bldg-is-flying-prod? b)
  (define bt (hash-ref b 'type 'unknown))
  (or (memq bt '(barracks-flying factory-flying starport-flying))
      (and (memq bt '(barracks factory starport))
           (or (eq? (hash-ref b 'flying? #f) #t)
               (eq? (hash-ref b 'is-flying #f) #t)))))

;; Identifies whether a grounded Barracks `b` is anchoring the main-ramp wall seal
;; via `terran-ramp-wall` metadata, explicit `wall-barracks-id`/`wall-barracks-pos`,
;; or structural geometry (flanked within <= 4.5t by >= 2 Supply Depots).
(define (barracks-is-ramp-wall-seal? b sanitized-obs ally-bldgs)
  (and (eq? (hash-ref b 'type 'unknown) 'barracks)
       (not (bldg-is-flying-prod? b))
       (let* ([bid (hash-ref b 'id 0)]
              [bx (exact->inexact (hash-ref b 'x -9999.0))]
              [by (exact->inexact (hash-ref b 'y -9999.0))]
              [rw (hash-ref sanitized-obs 'terran-ramp-wall #f)]
              [wb-id (hash-ref sanitized-obs 'wall-barracks-id #f)]
              [wb-pos (hash-ref sanitized-obs 'wall-barracks-pos #f)])
         (or (and (exact-integer? wb-id) (> wb-id 0) (= bid wb-id))
             (and (pair? wb-pos)
                  (let ([wx (exact->inexact (car wb-pos))]
                        [wy (exact->inexact (if (pair? (cdr wb-pos)) (cadr wb-pos) (cdr wb-pos)))])
                    (<= (dist2d-sq bx by wx wy) 2.25)))
             (and (hash? rw) (terran-wall-barracks-slot? rw bx by 1.75))
             (and (not (hash? rw))
                  (not wb-id)
                  (not wb-pos)
                  (>= (for/sum ([d (in-list ally-bldgs)]
                                #:when (and (memq (hash-ref d 'type 'unknown)
                                                  '(supply-depot supply-depot-lowered))
                                            (>= (hash-ref d 'build-progress 1.0) 0.5)
                                            (<= (dist2d-sq bx by
                                                           (exact->inexact (hash-ref d 'x 9999.0))
                                                           (exact->inexact (hash-ref d 'y 9999.0)))
                                                20.25)))
                        1)
                      2))))))

;; Returns #t when lifting ramp-wall Barracks `b` is safe:
;;   - Not a ramp-wall seal Barracks, OR
;;   - Explicit `allow-wall-barracks-lift?` is `#t`, OR
;;   - `frame >= SC2-TERRAN-WALL-RAX-PROTECT-UNTIL-FRAME` (5:00 / 6720f), OR
;;   - A backup seal structure (>= 3 Supply Depots within 6.5t OR another completed grounded
;;     Factory/Barracks/Bunker within 5.5t) already guards the ramp, OR
;;   - `factory-swap-ready?` is `#t` (an idle completed grounded Factory is immediately swapping
;;     into the wall slot) AND 0 enemy combat threats exist within 24.0t of the wall Barracks.
(define (terran-wall-barracks-lift-allowed? b sanitized-obs ally-bldgs enemy-units
                                            #:factory-swap-ready? [factory-swap-ready? #f]
                                            #:exclude-backup-id [exclude-backup-id 0])
  (cond
    [(not (barracks-is-ramp-wall-seal? b sanitized-obs ally-bldgs)) #t]
    [(eq? (hash-ref sanitized-obs 'allow-wall-barracks-lift? #f) #t) #t]
    [(>= (hash-ref sanitized-obs 'frame 0) SC2-TERRAN-WALL-RAX-PROTECT-UNTIL-FRAME) #t]
    [else
     (define bid (hash-ref b 'id 0))
     (define bx (exact->inexact (hash-ref b 'x 0.0)))
     (define by (exact->inexact (hash-ref b 'y 0.0)))
     (define nearby-depots
       (for/sum ([d (in-list ally-bldgs)]
                 #:when (and (memq (hash-ref d 'type 'unknown) '(supply-depot supply-depot-lowered))
                             (>= (hash-ref d 'build-progress 1.0) 0.5)
                             (<= (dist2d-sq bx by
                                            (exact->inexact (hash-ref d 'x 9999.0))
                                            (exact->inexact (hash-ref d 'y 9999.0)))
                                 42.25)))
         1))
     (define backup-bldg-near-ramp?
       (ormap (lambda (o)
                (define oid (hash-ref o 'id -1))
                (and (not (= oid bid))
                     (not (= oid exclude-backup-id))
                     (memq (hash-ref o 'type 'unknown) '(barracks factory bunker))
                     (bldg-complete? o)
                     (not (bldg-is-flying-prod? o))
                     (<= (dist2d-sq bx by
                                    (exact->inexact (hash-ref o 'x 9999.0))
                                    (exact->inexact (hash-ref o 'y 9999.0)))
                         30.25)))
              ally-bldgs))
     (define enemy-threat-near-wall?
       (ormap (lambda (e)
                (define et (hash-ref e 'type 'unknown))
                (and (not (fast-terran-swap-noncombat? et))
                     (not (hash-ref e 'is-hallucination #f))
                     (<= (dist2d-sq bx by
                                    (exact->inexact (hash-ref e 'x 9999.0))
                                    (exact->inexact (hash-ref e 'y 9999.0)))
                         576.0)))
              enemy-units))
     (or (>= nearby-depots 3)
         backup-bldg-near-ramp?
         (and factory-swap-ready? (not enemy-threat-near-wall?)))]))

;; Pro Terran Building Lift-Off & Add-On Swapping:
;; Swaps idle `Barracks` / `Factory` / `Starport` onto a pre-built `TechLab` or `Reactor`
;; with strict anti-thrash invariants:
;;   1. Both donor and recipient must have `build-progress >= 0.999`,
;;   2. Never strip `factory-techlab` off a `Factory` unless `allow-factory-techlab-strip?` is `#t`,
;;   3. Abort swaps (`'()`) when any enemy combat threat is within `18.0` tiles of `(base-x, base-y)`,
;;   4. Enforce a 1-to-1 add-on claim lock (at most 1 lifted/claiming building per free add-on)
;;      and a `448`-loop (`20s`) per-building re-lift cooldown, landing donors at `(donor-x, donor-y + 4.0)`.
(define (plan-terran-addon-swap obs)
  (define sanitized-obs (if (hash? obs) obs (hash)))
  (define frame (hash-ref sanitized-obs 'frame 0))
  (when (or (<= frame 0) (< frame (unbox LAST-TERRAN-SWAP-OBS-FRAME)))
    (hash-clear! TERRAN-RELIFT-COOLDOWN-UNTIL)
    (hash-clear! TERRAN-DONOR-OFFSET-PAD)
    (hash-clear! TERRAN-ADDON-CLAIM-LOCK))
  (set-box! LAST-TERRAN-SWAP-OBS-FRAME frame)

  (define raw-ally-bldgs (hash-ref sanitized-obs 'ally-buildings '()))
  (define ally-bldgs
    (if (list? raw-ally-bldgs)
        (filter hash? raw-ally-bldgs)
        '()))
  (define explicit-free-raw (hash-ref sanitized-obs 'free-addons '()))
  (define has-addon-or-flying-or-lock?
    (or (> (hash-count TERRAN-ADDON-CLAIM-LOCK) 0)
        (> (hash-count TERRAN-DONOR-OFFSET-PAD) 0)
        (and (list? explicit-free-raw) (pair? explicit-free-raw))
        (ormap (lambda (b)
                 (or (bldg-is-flying-prod? b)
                     (memq (hash-ref b 'type 'unknown) TERRAN-ADDON-SYMS)
                     (eq? (hash-ref b 'has-addon? #f) #t)
                     (not (not (hash-ref b 'addon #f)))
                     (> (hash-ref b 'add-on-tag 0) 0)))
               ally-bldgs)))

  (cond
    [(not has-addon-or-flying-or-lock?) '()]
    [else
     (define base-x (exact->inexact (hash-ref sanitized-obs 'base-x 32.0)))
     (define base-y (exact->inexact (hash-ref sanitized-obs 'base-y 32.0)))
     (define raw-enemy-units (hash-ref sanitized-obs 'enemy-units '()))
     (define enemy-units (if (list? raw-enemy-units) (filter hash? raw-enemy-units) '()))

     ;; Abort swaps immediately when any enemy combat threat is within 18.0 tiles of `(base-x, base-y)`
     (define enemy-threat-near-base?
       (ormap (lambda (e)
                (define et (hash-ref e 'type 'unknown))
                (and (not (fast-terran-swap-noncombat? et))
                     (not (hash-ref e 'is-hallucination #f))
                     (<= (dist2d-sq base-x base-y
                                    (exact->inexact (hash-ref e 'x 999.0))
                                    (exact->inexact (hash-ref e 'y 999.0)))
                         324.0)))
              enemy-units))
     (cond
       [enemy-threat-near-base? '()]
       [else
        (define all-ally-addons
          (filter (lambda (b)
                    (and (memq (hash-ref b 'type 'unknown) TERRAN-ADDON-SYMS)
                         (bldg-complete? b)))
                  ally-bldgs))
        (define attached-addon-ids
          (for/fold ([acc '()]) ([b (in-list ally-bldgs)])
            (define atag (hash-ref b 'add-on-tag 0))
            (if (and (exact-integer? atag) (> atag 0))
                (cons atag acc)
                acc)))
        (define (bldg-has-addon? b)
          (or (eq? (hash-ref b 'has-addon? #f) #t)
              (not (not (hash-ref b 'addon #f)))
              (> (hash-ref b 'add-on-tag 0) 0)
              (and (pair? all-ally-addons)
                   (let ([bx (+ (exact->inexact (hash-ref b 'x 0.0)) SC2-TERRAN-ADDON-OFFSET-X)]
                         [by (+ (exact->inexact (hash-ref b 'y 0.0)) SC2-TERRAN-ADDON-OFFSET-Y)])
                     (ormap (lambda (ad)
                              (<= (dist2d-sq bx by
                                             (exact->inexact (hash-ref ad 'x 9999.0))
                                             (exact->inexact (hash-ref ad 'y 9999.0)))
                                  1.5625))
                            all-ally-addons)))))
        (define (bldg-attached-addon-sym b)
          (define explicit (hash-ref b 'addon #f))
          (cond
            [(symbol? explicit) explicit]
            [else
             (define atag (hash-ref b 'add-on-tag 0))
             (define by-tag
               (and (exact-integer? atag) (> atag 0)
                    (findf (lambda (ad) (= (hash-ref ad 'id -1) atag)) all-ally-addons)))
             (cond
               [by-tag (hash-ref by-tag 'type 'unknown)]
               [else
                (define bx (+ (exact->inexact (hash-ref b 'x 0.0)) SC2-TERRAN-ADDON-OFFSET-X))
                (define by (+ (exact->inexact (hash-ref b 'y 0.0)) SC2-TERRAN-ADDON-OFFSET-Y))
                (define near-ad
                  (findf (lambda (ad)
                           (<= (dist2d-sq bx by
                                          (exact->inexact (hash-ref ad 'x 9999.0))
                                          (exact->inexact (hash-ref ad 'y 9999.0)))
                               1.5625))
                         all-ally-addons))
                (if near-ad (hash-ref near-ad 'type 'unknown) 'unknown)])]))

        (define ally-bldg-by-id
          (for/hasheqv ([b (in-list ally-bldgs)]
                        #:when (exact-integer? (hash-ref b 'id #f)))
            (values (hash-ref b 'id) b)))

        ;; Prune expired or satisfied add-on claims and donor offset records
        (when (> (hash-count TERRAN-ADDON-CLAIM-LOCK) 0)
          (define rm-claim-keys
            (for/fold ([acc '()]) ([(akey entry) (in-hash TERRAN-ADDON-CLAIM-LOCK)])
              (match-define (list ctag _if exp-f) entry)
              (define cb (hash-ref ally-bldg-by-id ctag #f))
              (if (or (and (> frame 0) (>= frame exp-f))
                      (not cb)
                      (and (not (bldg-is-flying-prod? cb)) (bldg-has-addon? cb)))
                  (cons akey acc)
                  acc)))
          (for ([akey (in-list rm-claim-keys)])
            (hash-remove! TERRAN-ADDON-CLAIM-LOCK akey)))
        (when (> (hash-count TERRAN-DONOR-OFFSET-PAD) 0)
          (define rm-donor-keys
            (for/fold ([acc '()]) ([(dtag entry) (in-hash TERRAN-DONOR-OFFSET-PAD)])
              (match-define (list _if exp-f pad-x pad-y _dax _day) entry)
              (define db (hash-ref ally-bldg-by-id dtag #f))
              (if (or (and (> frame 0) (>= frame exp-f))
                      (not db)
                      (and (not (bldg-is-flying-prod? db))
                           (<= (dist2d-sq (exact->inexact (hash-ref db 'x 0.0))
                                          (exact->inexact (hash-ref db 'y 0.0))
                                          pad-x pad-y)
                               2.25)))
                  (cons dtag acc)
                  acc)))
          (for ([dtag (in-list rm-donor-keys)])
            (hash-remove! TERRAN-DONOR-OFFSET-PAD dtag)))

        (define (addon-claim-key ad)
          (define aid (hash-ref ad 'id 0))
          (if (and (exact-integer? aid) (> aid 0))
              aid
              (+ (* 10000 (exact-round (* 2.0 (exact->inexact (hash-ref ad 'x 0.0)))))
                 (exact-round (* 2.0 (exact->inexact (hash-ref ad 'y 0.0)))))))

        (define (addon-claim-key-xy ax ay [ad-opt #f])
          (if ad-opt
              (addon-claim-key ad-opt)
              (+ (* 10000 (exact-round (* 2.0 ax)))
                 (exact-round (* 2.0 ay)))))

        (define (bldg-on-relift-cooldown? bid)
          (and (> frame 0)
               (< frame (hash-ref TERRAN-RELIFT-COOLDOWN-UNTIL bid 0))))

        (define (bldg-donated-addon? bid ax ay)
          (define dentry (hash-ref TERRAN-DONOR-OFFSET-PAD bid #f))
          (and dentry
               (<= (dist2d-sq ax ay (fifth dentry) (sixth dentry)) 4.0)))

        (define (addon-available-for-bldg? ad bid)
          (define ax (exact->inexact (hash-ref ad 'x 34.5)))
          (define ay (exact->inexact (hash-ref ad 'y 31.5)))
          (and (not (bldg-donated-addon? bid ax ay))
               (let ([lock (hash-ref TERRAN-ADDON-CLAIM-LOCK (addon-claim-key ad) #f)]
                     [xy-lock (hash-ref TERRAN-ADDON-CLAIM-LOCK (addon-claim-key-xy ax ay #f) #f)])
                 (and (or (not lock) (= (first lock) bid))
                      (or (not xy-lock) (= (first xy-lock) bid))))))

        (define (claim-addon-for-bldg! ad-or-false ax ay bid)
          (when (> bid 0)
            (define exp-f (+ (max 1 frame) SC2-TERRAN-ADDON-RELIFT-COOLDOWN-FRAMES))
            (when ad-or-false
              (hash-set! TERRAN-ADDON-CLAIM-LOCK (addon-claim-key ad-or-false) (list bid frame exp-f)))
            (hash-set! TERRAN-ADDON-CLAIM-LOCK (addon-claim-key-xy ax ay #f) (list bid frame exp-f))))

        (define orphaned-addons
          (filter (lambda (ad)
                    (define aid (hash-ref ad 'id 0))
                    (define ax (exact->inexact (hash-ref ad 'x 34.5)))
                    (define ay (exact->inexact (hash-ref ad 'y 31.5)))
                    (and (not (memv aid attached-addon-ids))
                         (not (ormap (lambda (b)
                                       (and (memq (hash-ref b 'type 'unknown) '(barracks factory starport))
                                            (not (bldg-is-flying-prod? b))
                                            (<= (dist2d-sq (- ax SC2-TERRAN-ADDON-OFFSET-X)
                                                           (+ ay (- SC2-TERRAN-ADDON-OFFSET-Y))
                                                           (exact->inexact (hash-ref b 'x 9999.0))
                                                           (exact->inexact (hash-ref b 'y 9999.0)))
                                                1.5625)))
                                     ally-bldgs))))
                  all-ally-addons))
        (define explicit-free-addons
          (if (list? explicit-free-raw) (filter hash? explicit-free-raw) '()))
        (define free-addons
          (append explicit-free-addons
                  (filter (lambda (ad)
                            (not (ormap (lambda (ef)
                                          (equal? (hash-ref ef 'id -1) (hash-ref ad 'id -2)))
                                        explicit-free-addons)))
                          orphaned-addons)))

        (define idle-lifted-list
          (filter (lambda (b)
                    (and (bldg-is-flying-prod? b)
                         (not (hash-ref b 'busy? #f))
                         (= (hash-ref b 'order-count 0) 0)))
                  ally-bldgs))

        ;; Separate lifted donors (which MUST land at `(donor-x, donor-y + 4.0)` away from the add-on
        ;; they just donated!) from lifted recipients/other idle lifted buildings.
        (define lifted-donor
          (findf (lambda (b) (hash-has-key? TERRAN-DONOR-OFFSET-PAD (hash-ref b 'id 0)))
                 idle-lifted-list))
        (define idle-lifted-recipient
          (findf (lambda (b) (not (hash-has-key? TERRAN-DONOR-OFFSET-PAD (hash-ref b 'id 0))))
                 idle-lifted-list))

        (define (bare-prod-ready? b)
          (define bid (hash-ref b 'id 0))
          (and (memq (hash-ref b 'type 'unknown) '(factory starport))
               (bldg-complete? b)
               (not (bldg-is-flying-prod? b))
               (not (bldg-has-addon? b))
               (not (hash-ref b 'busy? #f))
               (or (not (bldg-on-relift-cooldown? bid))
                   (ormap (lambda (ad)
                            (define lk (hash-ref TERRAN-ADDON-CLAIM-LOCK (addon-claim-key ad) #f))
                            (and lk (= (first lk) bid)))
                          free-addons))))

        (define (addon-sym-role ad-sym)
          (cond
            [(memq ad-sym '(barracks-techlab barracks-tech-lab
                            factory-techlab factory-tech-lab
                            starport-techlab starport-tech-lab
                            tech-lab techlab))
             'techlab]
            [(memq ad-sym '(barracks-reactor factory-reactor starport-reactor reactor))
             'reactor]
            [else 'unknown]))

        (define (obs-mentions-any-sym? keys syms)
          (for/or ([k (in-list keys)])
            (define v (hash-ref sanitized-obs k #f))
            (cond
              [(list? v) (ormap (lambda (x) (and (memq x syms) #t)) v)]
              [(hash? v) (for/or ([s (in-list syms)])
                           (define hv (hash-ref v s #f))
                           (and hv (or (eq? hv #t) (and (real? hv) (> hv 0)))))]
              [(symbol? v) (and (memq v syms) #t)]
              [else #f])))

        (define existing-starport-tl-cnt
          (for/sum ([b (in-list ally-bldgs)])
            (define bt (hash-ref b 'type 'unknown))
            (if (or (memq bt '(starport-techlab starport-tech-lab))
                    (and (eq? bt 'starport)
                         (eq? (addon-sym-role (bldg-attached-addon-sym b)) 'techlab)))
                1
                0)))

        (define bare-starport-ready
          (findf (lambda (b)
                   (and (bare-prod-ready? b)
                        (eq? (hash-ref b 'type 'unknown) 'starport)))
                 ally-bldgs))

        (define desired-addons-ht
          (let ([da (hash-ref sanitized-obs 'desired-addons #f)])
            (and (hash? da) da)))

        (define starport-needs-techlab-swap?
          (and (= existing-starport-tl-cnt 0)
               bare-starport-ready
               (or (eq? (hash-ref sanitized-obs 'target-starport-techlab? #f) #t)
                   (and desired-addons-ht
                        (eq? (hash-ref desired-addons-ht 'starport-techlab? #f) #t))
                   (obs-mentions-any-sym?
                    '(target-units target-upgrades recommended-units
                      recommended-upgrades desired-tech build-order-targets)
                    '(raven banshee-cloak starport-techlab)))))

        (define bare-fac-or-port
          (if starport-needs-techlab-swap?
              bare-starport-ready
              (findf bare-prod-ready? ally-bldgs)))

        (define (donor-attached-addon-complete? b)
          (define dx (exact->inexact (hash-ref b 'x 32.0)))
          (define dy (exact->inexact (hash-ref b 'y 32.0)))
          (define ax (exact->inexact (hash-ref b 'addon-x (+ dx SC2-TERRAN-ADDON-OFFSET-X))))
          (define ay (exact->inexact (hash-ref b 'addon-y (+ dy SC2-TERRAN-ADDON-OFFSET-Y))))
          (define ad-rec
            (findf (lambda (ad)
                     (<= (dist2d-sq ax ay
                                    (exact->inexact (hash-ref ad 'x 9999.0))
                                    (exact->inexact (hash-ref ad 'y 9999.0)))
                         1.5625))
                   all-ally-addons))
          (or (not ad-rec) (bldg-complete? ad-rec)))

        (define (addon-swap-role-matches? donor-ad-sym rec-type)
          (define role (addon-sym-role donor-ad-sym))
          (cond
            [(and starport-needs-techlab-swap? (eq? rec-type 'starport))
             (eq? role 'techlab)]
            [(and desired-addons-ht (eq? rec-type 'factory))
             (define want-tl? (eq? (hash-ref desired-addons-ht 'factory-techlab? #f) #t))
             (define want-rx? (eq? (hash-ref desired-addons-ht 'factory-reactor? #f) #t))
             (cond
               [(and want-tl? (not want-rx?)) (eq? role 'techlab)]
               [(and want-rx? (not want-tl?)) (eq? role 'reactor)]
               [else #t])]
            [(and desired-addons-ht (eq? rec-type 'starport))
             (define want-tl? (eq? (hash-ref desired-addons-ht 'starport-techlab? #f) #t))
             (define want-rx? (eq? (hash-ref desired-addons-ht 'starport-reactor? #f) #t))
             (cond
               [(and want-tl? (not want-rx?)) (eq? role 'techlab)]
               [(and want-rx? (not want-tl?)) (eq? role 'reactor)]
               [else #t])]
            [(and (eq? rec-type 'starport)
                  (not starport-needs-techlab-swap?)
                  (obs-mentions-any-sym?
                   '(target-units recommended-units build-order-targets)
                   '(medivac viking viking-fighter liberator))
                  (not (obs-mentions-any-sym?
                        '(target-units target-upgrades recommended-units
                          recommended-upgrades desired-tech build-order-targets)
                        '(raven banshee battlecruiser banshee-cloak starport-techlab))))
             (eq? role 'reactor)]
            [else #t]))

        ;; Donor eligibility:
        ;; - Must be complete (`build-progress >= 0.999`), grounded, idle, with completed addon,
        ;;   and NOT on `448`-loop cooldown.
        ;; - Never strip `factory-techlab` off a `Factory` unless `allow-factory-techlab-strip?`
        ;;   or `starport-needs-techlab-swap?` is `#t`.
        ;; - In live games (`mineral-harvesters` present), only strip `barracks-techlab` when
        ;;   `allow-barracks-techlab-strip?` or `starport-needs-techlab-swap?` is `#t`.
        (define allow-fac-tl-strip?
          (or (eq? (hash-ref sanitized-obs 'allow-factory-techlab-strip? #f) #t)
              (and starport-needs-techlab-swap? #t)))
        (define allow-rax-tl-strip?
          (or (eq? (hash-ref sanitized-obs 'allow-barracks-techlab-strip? #f) #t)
              (and starport-needs-techlab-swap? #t)
              (not (hash-has-key? sanitized-obs 'mineral-harvesters))))
        (define bare-fac-ready-for-swap?
          (and bare-fac-or-port
               (eq? (hash-ref bare-fac-or-port 'type 'unknown) 'factory)))
        (define rec-target-type
          (if bare-fac-or-port (hash-ref bare-fac-or-port 'type 'unknown) 'unknown))
        (define (donor-eligible? b)
          (define bid (hash-ref b 'id 0))
          (define btype (hash-ref b 'type 'unknown))
          (define ad-sym (bldg-attached-addon-sym b))
          (and (memq btype '(barracks factory))
               (bldg-complete? b)
               (not (bldg-is-flying-prod? b))
               (bldg-has-addon? b)
               (donor-attached-addon-complete? b)
               (not (hash-ref b 'busy? #f))
               (not (bldg-on-relift-cooldown? bid))
               (or (eq? rec-target-type 'unknown)
                   (addon-swap-role-matches? ad-sym rec-target-type))
               (cond
                 [(eq? btype 'barracks)
                  (and (or allow-rax-tl-strip?
                           (memq ad-sym '(barracks-reactor reactor)))
                       (terran-wall-barracks-lift-allowed?
                        b sanitized-obs ally-bldgs enemy-units
                        #:factory-swap-ready? bare-fac-ready-for-swap?
                        #:exclude-backup-id (if bare-fac-or-port (hash-ref bare-fac-or-port 'id 0) 0)))]
                 [else
                  (or allow-fac-tl-strip?
                      (memq ad-sym '(factory-reactor reactor)))])))
        ;; Always prefer a non-wall donor Barracks/Factory ahead of a ramp-wall Barracks!
        (define donor-rax-or-fac
          (or (findf (lambda (b)
                       (and (donor-eligible? b)
                            (not (barracks-is-ramp-wall-seal? b sanitized-obs ally-bldgs))))
                     ally-bldgs)
              (findf donor-eligible? ally-bldgs)))

        (define donor-land-actions
          (if lifted-donor
              (let* ([did (hash-ref lifted-donor 'id 0)]
                     [drec (hash-ref TERRAN-DONOR-OFFSET-PAD did)]
                     [pad-x (third drec)]
                     [pad-y (fourth drec)])
                (list (list 'land-building did pad-x pad-y)))
              '()))

        (define recipient-or-swap-actions
          (cond
            ;; Case 0a: Idle lifted non-donor Barracks/Factory/Starport + unclaimed/owned free TechLab/Reactor -> land & attach!
            [(and idle-lifted-recipient
                  (findf (lambda (ad) (addon-available-for-bldg? ad (hash-ref idle-lifted-recipient 'id 0)))
                         free-addons))
             => (lambda (addon)
                  (define rid (hash-ref idle-lifted-recipient 'id 0))
                  (define ax (exact->inexact (hash-ref addon 'x (+ base-x 6.5))))
                  (define ay (exact->inexact (hash-ref addon 'y (+ base-y 3.5))))
                  (claim-addon-for-bldg! addon ax ay rid)
                  (when (> frame 0)
                    (hash-set! TERRAN-RELIFT-COOLDOWN-UNTIL rid (+ frame SC2-TERRAN-ADDON-RELIFT-COOLDOWN-FRAMES)))
                  (list (list 'terran-addon-swap 0 rid ax ay)))]
            ;; Case 0b: Stranded idle lifted non-donor Barracks/Factory/Starport with no available free add-on -> land on clear ground!
            [idle-lifted-recipient
             (define bx (exact->inexact (hash-ref idle-lifted-recipient 'x (+ base-x 4.0))))
             (define by (exact->inexact (hash-ref idle-lifted-recipient 'y (+ base-y 4.0))))
             (list (list 'land-building (hash-ref idle-lifted-recipient 'id 0) bx by))]
            ;; Case 1: Free unattached TechLab/Reactor available + completed bare grounded Barracks/Factory/Starport
            [(and (not (null? free-addons))
                  (let ([cand-rec
                         (or bare-fac-or-port
                             (findf (lambda (b)
                                      (define bid (hash-ref b 'id 0))
                                      (and (eq? (hash-ref b 'type 'unknown) 'barracks)
                                           (bldg-complete? b)
                                           (not (bldg-is-flying-prod? b))
                                           (not (bldg-has-addon? b))
                                           (not (hash-ref b 'busy? #f))
                                           (not (bldg-on-relift-cooldown? bid))
                                           (terran-wall-barracks-lift-allowed?
                                            b sanitized-obs ally-bldgs enemy-units
                                            #:factory-swap-ready? #f)))
                                    ally-bldgs))])
                    (and cand-rec
                         (let ([avail-ad (findf (lambda (ad) (addon-available-for-bldg? ad (hash-ref cand-rec 'id 0)))
                                                free-addons)])
                           (and avail-ad (cons cand-rec avail-ad))))))
             => (lambda (pair-ca)
                  (define receiver (car pair-ca))
                  (define addon (cdr pair-ca))
                  (define rid (hash-ref receiver 'id 0))
                  (define ax (exact->inexact (hash-ref addon 'x 34.5)))
                  (define ay (exact->inexact (hash-ref addon 'y 31.5)))
                  (claim-addon-for-bldg! addon ax ay rid)
                  (list (list 'terran-addon-swap 0 rid ax ay)))]
            ;; Case 2: Readiness-driven active pro swap when no free add-ons exist
            [(and (null? donor-land-actions)
                  (null? free-addons)
                  bare-fac-or-port
                  donor-rax-or-fac
                  (not (eq? (hash-ref bare-fac-or-port 'type 'unknown)
                            (hash-ref donor-rax-or-fac 'type 'unknown)))
                  (or (not (hash-has-key? sanitized-obs 'mineral-harvesters))
                      (>= frame SC2-TERRAN-MIN-READINESS-SWAP-FRAME)))
             (define did (hash-ref donor-rax-or-fac 'id 0))
             (define rid (hash-ref bare-fac-or-port 'id 0))
             (define dx (exact->inexact (hash-ref donor-rax-or-fac 'x 32.0)))
             (define dy (exact->inexact (hash-ref donor-rax-or-fac 'y 32.0)))
             (define ax (exact->inexact (hash-ref donor-rax-or-fac 'addon-x (+ dx 2.5))))
             (define ay (exact->inexact (hash-ref donor-rax-or-fac 'addon-y (- dy 0.5))))
             (define donor-ad
               (findf (lambda (ad)
                        (<= (dist2d-sq ax ay
                                       (exact->inexact (hash-ref ad 'x 9999.0))
                                       (exact->inexact (hash-ref ad 'y 9999.0)))
                            1.5625))
                      all-ally-addons))
             (define exp-f (+ frame SC2-TERRAN-ADDON-RELIFT-COOLDOWN-FRAMES))
             (hash-set! TERRAN-RELIFT-COOLDOWN-UNTIL did exp-f)
             (hash-set! TERRAN-DONOR-OFFSET-PAD did (list frame exp-f dx (+ dy 4.0) ax ay))
             (claim-addon-for-bldg! donor-ad ax ay rid)
             (list (list 'terran-addon-swap did rid ax ay))]
            [else '()]))

        (append donor-land-actions recipient-or-swap-actions)])]))
