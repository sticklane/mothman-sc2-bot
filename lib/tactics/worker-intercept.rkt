#lang racket/base

(require racket/math racket/set
         (only-in "cannon-defense.rkt" attacking-target?)
         "../perception/frame-perception.rkt"
         (only-in "../perception/worker-route.rkt" make-worker-route-check)
         (only-in "../sc2-tech-graph.rkt" lookup-sc2-tech-node sc2-tech-node-build-frames)
         "../sc2-game-constants.rkt")

(provide worker-rush-clear? worker-rush-post in-mining-pocket? worker-rush-targets
         worker-rush-guard-post (struct-out guard-post) worker-defense-enemies other-base-contact
         worker-group-contact local-worker-contact
         worker-defense-plan (struct-out crossing)
         natural-builder-plan builder-charge-check continue-builder-approach!)

;; Terran construction exposes the SCV inside the footprint. A passing
;; scout beside an unfinished building is insufficient evidence.
(define (natural-builder-plan fp nx ny)
  (define (live? entry)
    (and (positive? (fp-entry-tag entry))
         (not (fp-entry-hallucination? entry))
         (eqv? (hash-ref (fp-entry-unit entry) 'display-type 1) 1))) ; physics: visible
  (define (inside? scv b half)
    (and (<= (abs (- (fp-entry-x scv) (fp-entry-x b))) half)
         (<= (abs (- (fp-entry-y scv) (fp-entry-y b))) half)))
  (define (builder b half)
    (for/first ([u (in-list (fp-grid-query-radius (frame-perception-enemy-ground-grid fp)
                                                  (fp-entry-x b) (fp-entry-y b)
                                                  SC2-TERRAN-BUILDER-RADIUS))]
                #:when (and (eq? (fp-entry-sym u) 'scv) (live? u)
                            (inside? u b half) (sc2-enemy-unit-targetable? (fp-entry-unit u))))
      (fp-entry-unit u)))
  (define target
    (and (positive? (fp-enemy-count fp 'scv))
         (= (length (frame-perception-ally-ths fp)) 1) ; physics: natural still unowned
         (for/or ([b (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                                    nx ny SC2-NATURAL-BLOCK-RADIUS))])
           (define half
             (case (fp-entry-sym b)
               [(command-center) 2.5] ; physics: 5x5 foundation
               [(bunker barracks factory starport) 1.5] ; physics: 3x3 foundation
               [else #f]))
           (and half (fp-entry-bldg? b) (not (fp-entry-air? b)) (live? b)
                (< (hash-ref (fp-entry-unit b) 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS)
                (builder b half)))))
  ;; Only a currently visible builder can trigger a new pull.
  (if target (list (cons target 2)) '())) ; governor-param: pair against one builder

(define (builder-charge-check fp home zones target evacuating)
  (define risk? (make-worker-route-check fp home #:siege-zones zones))
  (lambda (w)
    (or (hash-has-key? evacuating (hash-ref w 'id))
        (risk? (hash-ref w 'x) (hash-ref w 'y) (hash-ref target 'x) (hash-ref target 'y)))))

(struct approach (target frame))

;; A passing scout can reveal construction for just a few frames. Keep
;; the workers already moving there until they can see it for themselves.
;; Never issue a new order, or lease a replacement, from this memory.
(define (continue-builder-approach! state fp frame target previous enabled? eligible? dead
                                    home zones evacuating)
  (define prior (hash-ref state 'builder-approach #f))
  (define (stop!)
    (hash-remove! state 'builder-approach)
    '())
  (cond
    [target (hash-set! state 'builder-approach (approach target frame)) '()]
    [(not prior) '()]
    [(or (not enabled?) (null? previous)
         (not (<= 0 (- frame (approach-frame prior)) (SC2-SECONDS->FRAMES 16)))) ; governor-param: bound a stalled natural crossing
     (stop!)]
    [else
     (define old (approach-target prior))
     (define tag (hash-ref old 'id))
     (define x (hash-ref old 'x))
     (define y (hash-ref old 'y))
     (define unsafe? (builder-charge-check fp home zones old evacuating))
     (define (walking? w)
       (define tx (hash-ref w 'order-target-x #f))
       (define ty (hash-ref w 'order-target-y #f))
       ;; Scout vision can disappear mid-attack. The search radius covers
       ;; the whole foundation and does not imply melee contact.
       (and (or (attacking-target? w tag)
                (and (memv (hash-ref w 'order-ability-id 0) '(16 3794)) ; physics: MOVE
                     (real? tx) (real? ty)
                     (<= (+ (sqr (- tx x)) (sqr (- ty y))) (sqr SC2-TERRAN-BUILDER-RADIUS))))
            (> (+ (sqr (- (hash-ref w 'x) x)) (sqr (- (hash-ref w 'y) y)))
               (sqr 1.0)) ; physics: adjacent workers
            (eligible? w) (not (unsafe? w))))
     (define retained
       (if (or (set-member? dead tag) (fp-enemy-unit-by-tag fp tag))
           '()
           (for/list ([id (in-list previous)]
                      #:do [(define w (fp-ally-unit-by-tag fp id))]
                      #:when (and w (walking? w)))
             id)))
     (if (pair? retained) retained (stop!))]))

(define (grounded? hall)
  (and (real? (hash-ref hall 'x #f)) (real? (hash-ref hall 'y #f))
       (not (or (hash-ref hall 'flying? #f) (hash-ref hall 'flying #f)
                (hash-ref hall 'is-flying #f) (hash-ref hall 'in-transit? #f)))
       (>= (hash-ref hall 'build-progress 1.0) 0.85))) ; physics: same nearly ready threshold as the mining split

;; An attack on a worker can follow it all the way down the ramp. Stop the
;; pull when the whole wave clears the mining pocket, even if our first
;; combat unit just arrived. Protect exposed buildings and working miners.
(define (worker-rush-clear? fp rushers patches)
  (define post (worker-rush-post fp rushers patches))
  (and post (guard-post-clear? post)))

(define mining-pocket-radius 8.5) ; physics: hall footprint plus resource line

(define (clear-of-mines? fp rushers patches threatens? #:engaged? [engaged? #f]
                         #:minimum [minimum 3] #:weapon-range [weapon-range 0.0])
  ;; Keep a committed group together until the retreat clears the
  ;; defense perimeter. Use the same entry and release distances as
  ;; the pre-Pool surround to avoid recalling on every short step.
  (define hall-radius (if engaged? 11.0 mining-pocket-radius)) ; physics: extend to engaged melee
  (define contact-radius (+ weapon-range (if engaged? 4.5 3.0))) ; physics: building footprint and reach
  (define halls (frame-perception-ally-ths fp))
  (define (near? point bx by radius)
    (define x (hash-ref point 'x #f))
    (define y (hash-ref point 'y #f))
    (and (real? x) (real? y)
         (<= (+ (sqr (- x bx)) (sqr (- y by))) (sqr radius))))
  (define (clear-of-building? e)
    (not (fp-grid-ormap-within
          (frame-perception-ally-all-grid fp)
          (hash-ref e 'x) (hash-ref e 'y)
          contact-radius
          (lambda (u _d2) (and (fp-entry-bldg? u) (not (fp-entry-air? u)))))))
  (define (clear-patch? mp)
    (not (fp-grid-ormap-within
          (frame-perception-enemy-ground-grid fp)
          (hash-ref mp 'x) (hash-ref mp 'y)
          contact-radius
          (lambda (u _d2) (threatens? u)))))
  (and (pair? halls) (null? (cdr halls)) (grounded? (car halls))
       (>= (length rushers) minimum)
       (let ([bx (hash-ref (car halls) 'x)] [by (hash-ref (car halls) 'y)])
         (and (for/and ([e (in-list rushers)])
                (and (not (near? e bx by hall-radius))
                     (clear-of-building? e)))
              ;; A defender moving home on a gather order is still out in
              ;; the open. Test the patches, not the moving defender.
              (let ([home (filter (lambda (p) (near? p bx by SC2-BASE-RESOURCE-RADIUS))
                                  patches)])
                (and (pair? home) (andmap clear-patch? home)))))))

(struct guard-post (x y clear?) #:transparent)

(define (in-mining-pocket? post unit)
  (or (not post)
      (<= (+ (sqr (- (hash-ref unit 'x) (guard-post-x post)))
             (sqr (- (hash-ref unit 'y) (guard-post-y post))))
          (sqr mining-pocket-radius))))

(define (worker-rush-targets post enemies)
  (if post (filter (lambda (u) (in-mining-pocket? post u)) enemies) enemies))

;; Check the departing group independently. A second group inside the
;; base still needs defenders, but should not keep the pursuers outside.
(define (worker-rush-post fp rushers patches #:escort? [escort? #f])
  (define halls (frame-perception-ally-ths fp))
  (and (pair? halls) (null? (cdr halls)) (grounded? (car halls))
       (>= (length rushers) 3) ; physics: ignore scouts
       (let ([bx (hash-ref (car halls) 'x)]
             [by (hash-ref (car halls) 'y)])
         (define (outside? unit)
           (define d2 (+ (sqr (- bx (hash-ref unit 'x))) (sqr (- by (hash-ref unit 'y)))))
           (and (> d2 (sqr mining-pocket-radius))
                (<= d2 (sqr 22.0)))) ; physics: worker defense perimeter
         (define outside (filter outside? rushers))
         (and (or (not escort?)
                  (> (length outside) (length (frame-perception-ally-combat-units fp))))
              (clear-of-mines? fp outside patches
                               (lambda (e)
                                 (and (fp-entry-true-worker? e)
                                      (outside? (fp-entry-unit e)))))
              (guard-post bx by (= (length rushers) (length outside)))))))

(define (worker-rush-guard-post fp enemies neutrals)
  (and (>= (length enemies) 3) ; physics: worker group, not individual scouts
       (andmap (lambda (e) (and (fp-entry-true-worker? e)
                                (not (fp-entry-hallucination? e))
                                (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1)))
               enemies)
       (let ([post (worker-rush-post
                    fp (map fp-entry-unit enemies)
                    (filter (lambda (u) (positive? (hash-ref u 'mineral-contents 0))) neutrals)
                    #:escort? #t)])
         (and post
              (fp-grid-ormap-within
               (frame-perception-ally-ground-grid fp)
               (guard-post-x post) (guard-post-y post) SC2-BASE-RESOURCE-RADIUS
               (lambda (e _d2) (fp-entry-true-worker? e)) #:include-bldgs? #f)
              post))))

(define hall-melee-radius 4.5) ; physics: 5x5 town hall footprint plus melee reach

(define (contacts grid x y [radius hall-melee-radius])
  (for/list ([ee (in-list (fp-grid-query-radius
                            grid x y radius
                            #:include-bldgs? #f))]
             #:when (and (memq (fp-entry-sym ee) '(zergling zealot))
                         (not (fp-entry-hallucination? ee))
                         (eqv? (hash-ref (fp-entry-unit ee) 'display-type 1) 1)))
    ee))

(define (multiple? xs) (and (pair? xs) (pair? (cdr xs))))

;; Drones sent down the ramp before the Pool finishes can meet the
;; incoming wave alone. In replay 9f0d0acc the main group joined the
;; natural after Pool completion. Keep defending workers already there.
(define (wait-for-pool? fp x y attackers)
  (and (positive? (fp-ally-in-prog-count fp 'spawning-pool))
       (zero? (fp-ally-count fp 'spawning-pool))
       (zero? (fp-ally-count fp 'zergling))
       (andmap (lambda (e) (eq? (fp-entry-sym e) 'zergling)) attackers)
       (not (fp-grid-ormap-within
             (frame-perception-ally-ground-grid fp) x y SC2-BASE-RESOURCE-RADIUS
             (lambda (e _d2) (fp-entry-true-worker? e))
             #:include-bldgs? #f))))

(struct crossing (wait? reason enemies site hp budget walk hatch larva) #:transparent)

;; In the Hatch-first defense in 9f0d0acc the large Drone group left
;; shortly before the first Zerglings hatched. Pool completion alone
;; gave our workers a full training cycle to fight unsupported.
;; Report the branch that actually controlled the pull. Unknown timings
;; stay absent, including when a second contact overrides the crossing.
(define (crossing-decision fp enemies engaged?)
  (define halls (frame-perception-ally-ths fp))
  (and (pair? enemies)
       (= (length halls) 2) ; physics: main and natural
       (positive? (fp-ally-total-count fp 'spawning-pool))
       (zero? (fp-ally-count fp 'zergling))
       (zero? (fp-ally-count fp 'queen))
       (null? (frame-perception-ally-ground-combat fp))
       (for/and ([e (in-list enemies)])
         (and (eq? (hash-ref e 'type #f) 'zergling)
              (eqv? (hash-ref e 'display-type 1) 1)
              (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))))
       (let ()
         (define n (length enemies))
         (define larva (fp-ally-count fp 'larva))
         (define (release reason [hall #f])
           (crossing #f reason n (and hall (hash-ref hall 'id #f))
                     (and hall (hash-ref hall 'hp #f)) #f #f #f larva))
         (define (inside? e hall)
           (<= (+ (sqr (- (hash-ref hall 'x) (hash-ref e 'x)))
                  (sqr (- (hash-ref hall 'y) (hash-ref e 'y))))
               (sqr 16.0))) ; physics: worker defense perimeter
         (or (and engaged? (release 'already-engaged))
             (for/or ([hall (in-list halls)] #:when (grounded? hall))
               (define home (if (eq? hall (car halls)) (cadr halls) (car halls)))
               (define grid (frame-perception-ally-ground-grid fp))
               (and (grounded? home)
                    (>= (hash-ref home 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS)
                    (for/and ([e (in-list enemies)])
                      (and (inside? e hall) (not (inside? e home))))
                    (cond
                      [(for/or ([e (in-list enemies)])
                         (fp-grid-ormap-within
                          grid (hash-ref e 'x) (hash-ref e 'y)
                          1.5 ; physics: worker melee reach between observations
                          (lambda (u _d2) (fp-entry-true-worker? u))
                          #:include-bldgs? #f))
                       (release 'worker-contact hall)]
                      [(fp-grid-ormap-within
                        grid (hash-ref hall 'x) (hash-ref hall 'y) SC2-BASE-RESOURCE-RADIUS
                        (lambda (e _d2) (or (fp-entry-true-worker? e) (fp-entry-combat? e)))
                        #:include-bldgs? #f)
                       (release 'occupied hall)]
                      [else (time-crossing fp home hall n larva)])))
             (release 'no-isolated-front)))))

(define (time-crossing fp home hall n larva)
  (define hx (hash-ref home 'x))
  (define hy (hash-ref home 'y))
  (define (distance2 x y)
    (+ (sqr (- x (hash-ref hall 'x))) (sqr (- y (hash-ref hall 'y)))))
  (define speed (hash-ref (sc2-unit-combat-stats 'drone) 'speed))
  (define walk (/ (sqrt (distance2 hx hy)) speed))
  (define ling (sc2-unit-combat-stats 'zergling))
  ;; Budget the crossing and one attack cycle without assuming armor
  ;; or regeneration. A low Hatchery needs immediate help.
  (define hp (hash-ref hall 'hp #f))
  (define dps (* n (hash-ref ling 'ground-dps)))
  (define train (/ (sc2-tech-node-build-frames (lookup-sc2-tech-node 'zergling)) SC2-FASTER-FPS))
  (define (nearby h)
    (fp-grid-query-radius (frame-perception-ally-ground-grid fp)
                          (hash-ref h 'x) (hash-ref h 'y) SC2-BASE-RESOURCE-RADIUS
                          #:include-bldgs? #f))
  (define group (nearby home))
  ;; Miners can start behind the Hatchery. Budget for the trailing
  ;; worker, not just the distance between the buildings.
  (define farthest
    (for/fold ([d2 0.0]) ([e (in-list group)] #:when (fp-entry-true-worker? e))
      (max d2 (distance2 (fp-entry-x e) (fp-entry-y e)))))
  (define last-arrival (max walk (/ (sqrt farthest) speed)))
  (define budget (* dps (+ last-arrival (hash-ref ling 'weapon-period))))
  (define-values (remaining supply-only?)
    (for*/fold ([eta #f] [supply? #t])
               ([units (in-list (list group (nearby hall)))]
                [e (in-list units)] #:when (eq? (fp-entry-sym e) 'egg))
      (define u (fp-entry-unit e))
      (define progress (hash-ref u 'order-progress #f))
      (case (hash-ref u 'order-ability-id #f)
        [(1343) ; physics: LARVATRAIN_ZERGLING
         (values (if (and (real? progress) (<= 0 progress 1))
                     (min (or eta train) (* train (- 1.0 progress)))
                     eta)
                 #f)]
        [(1344) (values eta supply?)] ; physics: LARVATRAIN_OVERLORD
        [else (values eta #f)])))
  (define (decision wait? reason)
    (crossing wait? reason n (hash-ref hall 'id #f) hp budget walk remaining larva))
  (cond
    [(not (positive? farthest)) (decision #f 'no-miners)]
    [(not (real? hp)) (decision #f 'unknown-health)]
    [(not (> hp budget)) (decision #f 'health-margin)]
    [remaining (if (> remaining walk) (decision #t 'hatching) (decision #f 'time-to-cross))]
    [(not supply-only?) (decision #f 'unconfirmed-egg)]
    [(positive? larva) (decision #t 'larva-available)]
    [else (decision #f 'no-larva)]))

;; A pack circling the last base can draw miners out of the pocket.
;; Keep the pull active while a shooter can still hit a patch, building
;; or friendly unit. Trailing shooters still count in the charge check.
(define (raiders-clear? fp enemies patches engaged?)
  (define (reach sym)
    (define stats (hash-ref SC2-UNIT-COMBAT-STATS-TABLE sym #f))
    (cond
      [(eq? sym 'zergling) 0.0]
      [(and stats (positive? (hash-ref stats 'speed))
            (positive? (hash-ref stats 'ground-dps))
            (> (hash-ref stats 'ground-range) 1.0)) ; physics: ranged fire
       (hash-ref stats 'ground-range)]
      [else #f]))
  (define (range-of e) (reach (hash-ref e 'type (hash-ref e 'unit-type #f))))
  (and (pair? patches) (pair? enemies)
       (for/and ([e (in-list enemies)])
         (and (range-of e) (eqv? (hash-ref e 'display-type 1) 1)))
       (clear-of-mines? fp enemies patches
                        (lambda (e) (reach (fp-entry-sym e)))
                        #:weapon-range (apply max (map range-of enemies))
                        #:engaged? engaged? #:minimum 1) ; physics: the final raider can leave alone
       (for/and ([e (in-list enemies)])
         (not (fp-grid-ormap-within
               (frame-perception-ally-ground-grid fp) (hash-ref e 'x) (hash-ref e 'y)
               (+ (range-of e) 1.5) ; physics: collision radii and movement between observations
               (lambda (u _d2)
                 ;; A miner chasing a withdrawing pack cannot keep the
                 ;; entire line engaged once the pocket is clear.
                 (if (fp-entry-true-worker? u)
                     (not (eqv? (hash-ref (fp-entry-unit u) 'order-ability-id #f) 23)) ; physics: Attack
                     (fp-entry-combat? u)))
               #:include-bldgs? #f)))))

;; Keep the established breach and proxy checks first. While a second base
;; finishes, a melee pack already at its footprint can warrant a pull.
(define (worker-defense-enemies fp units buildings hostile? cannon-zone?
                                #:patches [patches '()] #:engaged? [engaged? #f])
  (define-values (targets decision)
    (worker-defense-plan fp units buildings hostile? cannon-zone?
                         #:patches patches #:engaged? engaged?))
  targets)

(define (worker-defense-plan fp units buildings hostile? cannon-zone? #:patches patches #:engaged? engaged?)
  (define candidates (worker-defense-candidates fp units buildings hostile? cannon-zone? patches engaged?))
  (define decision (crossing-decision fp candidates engaged?))
  (values (if (and decision (crossing-wait? decision)) '() candidates) decision))

(define (worker-defense-candidates fp units buildings hostile? cannon-zone? patches engaged?)
  ;; Effects in the mineral line still matter for dodging. They cannot
  ;; take a hit or justify pulling extra miners into a chase.
  (define us (filter (lambda (u) (and (sc2-enemy-unit-targetable? u) (hostile? u))) units))
  (define bs (filter hostile? buildings))
  (define halls (frame-perception-ally-ths fp))
  (cond
    [(pair? bs) (append us bs)]
    [(raiders-clear? fp us patches engaged?) '()]
    [(or (pair? us) (not (multiple? halls))
         (null? (frame-perception-ally-completed-ths fp))) us]
    [else
     (or (for/or ([hall (in-list halls)]
                  #:when (and (grounded? hall)
                              (< (hash-ref hall 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS)))
           (define x (hash-ref hall 'x))
           (define y (hash-ref hall 'y))
           (define attackers (contacts (frame-perception-enemy-ground-grid fp) x y))
           (and (multiple? attackers) (not (cannon-zone? x y))
                (not (wait-for-pool? fp x y attackers))
                (for/and ([e (in-list attackers)])
                  (not (cannon-zone? (fp-entry-x e) (fp-entry-y e))))
                (map fp-entry-unit attackers)))
         '())]))

(define (nearest-hall halls cx cy eligible?)
  (for/fold ([best #f] [distance +inf.0] #:result best)
            ([hall (in-list halls)] #:when (grounded? hall))
    (define x (exact->inexact (hash-ref hall 'x)))
    (define y (exact->inexact (hash-ref hall 'y)))
    (define d (+ (sqr (- x cx)) (sqr (- y cy))))
    (if (and (< d distance) (eligible? x y))
        (values (cons x y) d)
        (values best distance))))

;; A second group can lose the fight when the attackers turn from the
;; town hall to its defenders. Keep the wider search tied to actual melee.
(define (defense-contact? fp x y)
  (define enemies (frame-perception-enemy-ground-grid fp))
  (define nearby (contacts enemies x y mining-pocket-radius))
  (and (multiple? nearby)
       (or (multiple?
            (filter (lambda (e)
                      (<= (+ (sqr (- (fp-entry-x e) x)) (sqr (- (fp-entry-y e) y)))
                          (sqr hall-melee-radius)))
                    nearby))
           (for/or ([e (in-list nearby)])
             (fp-grid-ormap-within
              (frame-perception-ally-ground-grid fp) (fp-entry-x e) (fp-entry-y e)
              1.5 ; physics: melee reach between observations
              (lambda (u _) (fp-entry-true-worker? u))
              #:include-bldgs? #f)))))

;; A pull can start outside the squad's local scan. Aim at the nearest
;; threatened hall on the minimap, keeping defenders home in a split attack.
(define (other-base-contact fp thx thy)
  (define halls (frame-perception-ally-ths fp))
  (define grid (frame-perception-enemy-ground-grid fp))
  (and (multiple? halls)
       (not (fp-grid-ormap-within
             grid thx thy 16.0 ; physics: local combat breach perimeter used by worker leases
             (lambda (ee _d2) (or (fp-entry-combat? ee) (fp-entry-true-worker? ee)))
             #:include-bldgs? #f))
       (nearest-hall halls thx thy
                     (lambda (x y) (defense-contact? fp x y)))))

;; In a mixed squad the army may be across the map. A melee pack
;; hitting the workers' own base takes priority over the squad anchor.
(define (local-worker-contact fp miners tx ty)
  (define halls (frame-perception-ally-ths fp))
  (define (in-line? x y hx hy)
    (<= (+ (sqr (- x hx)) (sqr (- y hy))) (sqr mining-pocket-radius)))
  (and (multiple? halls) (multiple? miners)
       (let ([first (fp-ally-unit-by-tag fp (car miners))])
         (nearest-hall
          halls (hash-ref first 'x) (hash-ref first 'y)
          (lambda (x y)
            (and (not (in-line? tx ty x y))
                 (in-line? (hash-ref first 'x) (hash-ref first 'y) x y)
                 (defense-contact? fp x y)
                 (for/and ([tag (in-list (cdr miners))])
                   (define u (fp-ally-unit-by-tag fp tag))
                   (in-line? (hash-ref u 'x) (hash-ref u 'y) x y))))))))

;; The squad's home point can already be the expansion. Anchor the local
;; threat check to the workers just as we do when the camera is on them.
(define (worker-group-contact fp cx cy home-x home-y)
  (define halls (frame-perception-ally-ths fp))
  (define nearest
    (and (multiple? halls) (nearest-hall halls cx cy (lambda (x y) #t))))
  ;; Past the midpoint the destination becomes the nearest hall. Falling
  ;; back to the squad's home anchor here would reverse an off-camera
  ;; pull while the same melee pack is still attacking the destination.
  (and nearest
       (let ([x (car nearest)] [y (cdr nearest)])
         (if (and (> (+ (sqr (- x home-x)) (sqr (- y home-y)))
                     (sqr 10.5)) ; physics: minimap worker leash around the squad anchor
                  (defense-contact? fp x y))
             nearest
             (other-base-contact fp x y)))))
