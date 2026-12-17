#lang racket/base

(require racket/math
         "../perception/frame-perception.rkt"
         (only-in "../sc2-tech-graph.rkt" lookup-sc2-tech-node sc2-tech-node-build-frames)
         "../sc2-game-constants.rkt")

(provide worker-rush-clear? worker-rush-post in-mining-pocket? worker-rush-targets
         worker-rush-guard-post (struct-out guard-post) worker-defense-enemies other-base-contact
         worker-group-contact local-worker-contact)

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
                         #:minimum [minimum 3])
  ;; Keep a committed group together until the retreat clears the
  ;; defense perimeter. Use the same entry and release distances as
  ;; the pre-Pool surround to avoid recalling on every short step.
  (define hall-radius (if engaged? 11.0 mining-pocket-radius)) ; physics: extend to engaged melee
  (define contact-radius (if engaged? 4.5 3.0)) ; physics: building footprint and melee contact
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

;; In the Hatch-first defense in 9f0d0acc the large Drone group left
;; shortly before the first Zerglings hatched. Pool completion alone
;; gave our workers a full training cycle to fight unsupported.
(define (wait-for-reinforcements? fp enemies)
  (define halls (frame-perception-ally-ths fp))
  (and (pair? enemies)
       (= (length halls) 2) ; physics: main and natural
       ;; The natural can finish first. Its completion expands the
       ;; breach perimeter before the Pool can produce defenders.
       (positive? (fp-ally-total-count fp 'spawning-pool))
       (zero? (fp-ally-count fp 'zergling))
       (zero? (fp-ally-count fp 'queen))
       (null? (frame-perception-ally-ground-combat fp))
       (for/and ([e (in-list enemies)])
         (and (eq? (hash-ref e 'type #f) 'zergling)
              (eqv? (hash-ref e 'display-type 1) 1)
              (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))))
       (for/or ([hall (in-list halls)] #:when (grounded? hall))
         (define x (hash-ref hall 'x))
         (define y (hash-ref hall 'y))
         (define home (if (eq? hall (car halls)) (cadr halls) (car halls)))
         (and (grounded? home)
              (>= (hash-ref home 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS)
              ;; Include trailing Zerglings in the same breach. Once
              ;; any reach the other base, keep its defenders available.
              (for/and ([e (in-list enemies)])
                (define ex (hash-ref e 'x))
                (define ey (hash-ref e 'y))
                (define breach2 (sqr 16.0)) ; physics: worker defense perimeter
                (and (<= (+ (sqr (- x ex)) (sqr (- y ey))) breach2)
                     (> (+ (sqr (- (hash-ref home 'x) ex))
                           (sqr (- (hash-ref home 'y) ey))) breach2)
                     (not (fp-grid-ormap-within
                           (frame-perception-ally-ground-grid fp) ex ey
                           1.5 ; physics: worker melee reach between observations
                           (lambda (u _d2) (fp-entry-true-worker? u))
                           #:include-bldgs? #f))))
              (not (fp-grid-ormap-within
                    (frame-perception-ally-ground-grid fp) x y SC2-BASE-RESOURCE-RADIUS
                    (lambda (e _d2) (or (fp-entry-true-worker? e) (fp-entry-combat? e)))
                    #:include-bldgs? #f))
              (can-time-crossing? fp home hall (length enemies))))))

(define (can-time-crossing? fp home hall n)
  (define hx (hash-ref home 'x))
  (define hy (hash-ref home 'y))
  (define (distance2 x y)
    (+ (sqr (- x (hash-ref hall 'x))) (sqr (- y (hash-ref hall 'y)))))
  (define speed (hash-ref (sc2-unit-combat-stats 'drone) 'speed))
  (define walk (/ (sqrt (distance2 hx hy)) speed))
  (define ling (sc2-unit-combat-stats 'zergling))
  ;; Budget the crossing and one attack cycle without assuming armor
  ;; or regeneration. A low Hatchery needs immediate help.
  (define hp (hash-ref hall 'hp 0))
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
  (define crossing (max walk (/ (sqrt farthest) speed)))
  (and (positive? farthest) (real? hp)
       (> hp (* dps (+ crossing (hash-ref ling 'weapon-period))))
       (let ()
         ;; A supply egg can already be morphing when the Pool
         ;; finishes. It does not consume another free Larva.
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
         ;; Use the first hatch at either base. Until it starts,
         ;; only wait if a Larva is available and the hall can last.
         (if remaining (> remaining walk)
             (and supply-only? (positive? (fp-ally-count fp 'larva)))))))


;; A pack circling a lone base can draw nearly all workers away
;; from their patches. Keep supporting allies already in melee.
(define (lings-clear? fp enemies patches engaged?)
  (and (pair? patches) (pair? enemies)
       (for/and ([e (in-list enemies)])
         (and (eq? (hash-ref e 'type (hash-ref e 'unit-type #f)) 'zergling)
              (eqv? (hash-ref e 'display-type 1) 1)))
       (clear-of-mines? fp enemies patches
                        (lambda (e) (eq? (fp-entry-sym e) 'zergling))
                        #:engaged? engaged? #:minimum 1) ; physics: a thinning pack can leave a single Ling
       (for/and ([e (in-list enemies)])
         (not (fp-grid-ormap-within
               (frame-perception-ally-ground-grid fp) (hash-ref e 'x) (hash-ref e 'y)
               1.5 ; physics: worker melee reach between observations
               (lambda (u _d2) (or (fp-entry-true-worker? u) (fp-entry-combat? u)))
               #:include-bldgs? #f)))))

;; Keep the established breach and proxy checks first. While a second base
;; finishes, a melee pack already at its footprint can warrant a pull.
(define (worker-defense-enemies fp units buildings hostile? cannon-zone?
                                #:patches [patches '()] #:engaged? [engaged? #f])
  (define candidates (worker-defense-candidates fp units buildings hostile? cannon-zone? patches engaged?))
  (if (and (not engaged?) (wait-for-reinforcements? fp candidates)) '() candidates))

(define (worker-defense-candidates fp units buildings hostile? cannon-zone? patches engaged?)
  (define us (filter hostile? units))
  (define bs (filter hostile? buildings))
  (define halls (frame-perception-ally-ths fp))
  (cond
    [(pair? bs) (append us bs)]
    [(lings-clear? fp us patches engaged?) '()]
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
