#lang racket/base

;; =============================================================================
;; Supervised Causal Opponent-State Predictor Trainer & Replay Auditor
;; (`tools/train-owm-state-net.rkt`)
;;
;; Trains `lib/neural/owm-state-net.rkt` (`32 -> 48 -> 32 -> 12` GELU MLP +
;; Linear Skip) across ALL valid 1v1 LotV replays in `replays/pro_corpus/`
;; (both perspectives) plus unique cached ladder replays in:
;;   - `/tmp/prod_replays_dec04`
;;   - `/tmp/prod_replays_dec05`
;;   - `/tmp/prod_replays_w29`
;;   - `/tmp/prod_replays_w30`
;;
;; Enforces:
;;   1. Strict replay-ID-disjoint 80% train / 20% held-out validation split
;;      (zero game overlap across both perspectives; #5176680 and #5176681
;;      strictly held out in the 20% validation set).
;;   2. 100% morph-clean MPQ tracker ground-truth & causal fog-of-war vision
;;      simulation (excludes Zerg Drone->Structure and Protoss Templar->Archon
;;      morphs from combat deaths; includes morphing combat cocoons).
;;   3. Pinball quantile calibration (`tau = 0.50` for `army-val-p50`,
;;      `tau = 0.80` for `army-val-p80`), Huber losses on workers/bases/gases/
;;      upgrades, and cross-entropy on 5-clade combat shares.
;;   4. Writes trained weights to `lib/neural/owm-state-weights.rkt` and full
;;      held-out evaluation + #5176680/#5176681 audit JSON to
;;      `/tmp/w31_owm_training/owm_state_net_eval.json`.
;; =============================================================================

(require file/sha1
         json
         racket/cmdline
         racket/file
         racket/fixnum
         racket/flonum
         racket/format
         racket/list
         racket/match
         racket/math
         racket/path
         racket/port
         racket/random
         racket/set
         racket/string
         "../lib/neural/owm-state-weights.rkt"
         "../lib/neural/owm-state-net.rkt"
         "../lib/neural/owm-training-frame.rkt"
         "../lib/sc2-game-constants.rkt"
         "../lib/sc2-mpq-replay-parser.rkt")

(provide (struct-out owm-replay-sample)
         (struct-out owm-net-weights)
         discover-all-owm-replays
         is-held-out-val-game?
         parse-replay-owm-samples
         (struct-out logged-scouting)
         local-owm-samples
         audit-replay-checkpoints
         evaluate-legacy-envelope-baseline
         evaluate-sample-with-weights
         train-owm-state-weights
         evaluate-owm-dataset-metrics
         write-owm-state-weights-file!)

;; -----------------------------------------------------------------------------
;; 1. Data Structures & Constants
;; -----------------------------------------------------------------------------

(struct owm-replay-sample
  (game-id
   cohort-sym          ;; 'pro-corpus | 'ladder-arena
   our-race
   enemy-race
   sec
   frame
   x-vec               ;; 32-dim flvector
   vis-army-w          ;; visible enemy army weighted (1.0*M + 1.5*G)
   vis-army-unw        ;; visible enemy army unweighted (1.0*M + 1.0*G)
   conf-bases          ;; confirmed enemy bases
   conf-gases          ;; confirmed enemy gases
   seen-prod           ;; seen primary + tech prod count
   scouted-main?       ;; boolean
   seen-upgs           ;; seen enemy combat upgrades
   retained-army-w     ;; 90s exponentially decayed fog-retained weighted army
   dt-combat-sec       ;; seconds since last enemy combat unit seen
   unacc-physics-w     ;; causal physics unaccounted weighted resources
   ;; Ground-truth enemy targets at `frame`:
   true-workers
   true-bases
   true-gases
   true-army-w
   true-army-ip-w      ;; true_army_w + in_progress_army_w (for audit diagnostics)
   true-army-unw
   true-upgs
   true-clades-vec     ;; 5-dim flvector: bio-light, armored-mech-robo, splash-siege, flyer-harass, capital-air
   sample-weight)
  #:transparent)

(struct owm-net-weights
  (w-skip b-out w1 b1 w2 b2 w3)
  #:transparent)

(struct sim-live-unit
  ([pid #:mutable]
   [utype #:mutable]
   [ready? #:mutable]
   init-gl
   [done-sec #:mutable]
   [x #:mutable]
   [y #:mutable]
   is-start-th?)
  #:transparent)

(struct sim-pad-entry
  (x y is-enemy-main? is-enemy-nat? is-enemy-third?
   [state #:mutable]          ;; 'unscouted | 'confirmed-base | 'confirmed-empty
   [last-seen-sec #:mutable]
   [last-cleared-sec #:mutable])
  #:transparent)

(define SQRT-2-OVER-PI 0.7978845608028654)

(define (to-fl v [fallback 0.0])
  (cond
    [(flonum? v) (if (or (nan? v) (infinite? v)) fallback v)]
    [(real? v)
     (define f (real->double-flonum v))
     (if (or (nan? f) (infinite? f)) fallback f)]
    [else fallback]))

(define (flclamp x lo hi)
  (flmin hi (flmax lo x)))

(define (flsigmoid-s z)
  (cond
    [(fl>= z 20.0) 1.0]
    [(fl<= z -20.0) 0.0]
    [else (fl/ 1.0 (fl+ 1.0 (flexp (fl- 0.0 z))))]))

(define (flsoftplus-s z)
  (cond
    [(fl>= z 20.0) z]
    [(fl<= z -20.0) (flexp z)]
    [else (fl+ (flmax 0.0 z) (fllog (fl+ 1.0 (flexp (fl- 0.0 (flabs z))))))]))

(define (fltanh-s x)
  (cond
    [(fl>= x 15.0) 1.0]
    [(fl<= x -15.0) -1.0]
    [else
     (let ([e2 (flexp (fl* -2.0 x))])
       (fl/ (fl- 1.0 e2) (fl+ 1.0 e2)))]))

(define (flgelu-s x)
  (cond
    [(fl>= x 10.0) x]
    [(fl<= x -10.0) 0.0]
    [else
     (let* ([x3 (fl* x (fl* x x))]
            [inner (fl* SQRT-2-OVER-PI (fl+ x (fl* 0.044715 x3)))]
            [th (fltanh-s inner)])
       (fl* 0.5 (fl* x (fl+ 1.0 th))))]))

(define (flgelu-grad-s x)
  (cond
    [(fl>= x 10.0) 1.0]
    [(fl<= x -10.0) 0.0]
    [else
     (let* ([x2 (fl* x x)]
            [x3 (fl* x x2)]
            [inner (fl* SQRT-2-OVER-PI (fl+ x (fl* 0.044715 x3)))]
            [th (fltanh-s inner)]
            [sech2 (fl- 1.0 (fl* th th))]
            [dinner (fl* SQRT-2-OVER-PI (fl+ 1.0 (fl* 0.134145 x2)))])
       (fl+ (fl* 0.5 (fl+ 1.0 th))
            (fl* 0.5 (fl* x (fl* sech2 dinner)))))]))

(define (dist-xy x1 y1 x2 y2)
  (define dx (fl- (to-fl x1) (to-fl x2)))
  (define dy (fl- (to-fl y1) (to-fl y2)))
  (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))

(define (round-n v [digits 4])
  (define scale (expt 10.0 digits))
  (/ (round (* (to-fl v 0.0) scale)) scale))

(define (b->s b)
  (cond
    [(bytes? b) (bytes->string/utf-8 b #\?)]
    [(string? b) b]
    [else ""]))

;; -----------------------------------------------------------------------------
;; 2. Canonical SC2 Tracker Unit, Structure, Morph & Clade Tables
;; -----------------------------------------------------------------------------

(define WORKER-STR-SET
  (hash "Drone" #t "DroneBurrowed" #t "SCV" #t "Probe" #t))

(define TH-STR-SET
  (hash "Hatchery" #t "Lair" #t "Hive" #t
        "CommandCenter" #t "CommandCenterFlying" #t
        "OrbitalCommand" #t "OrbitalCommandFlying" #t "PlanetaryFortress" #t
        "Nexus" #t))

(define GAS-STR-SET
  (hash "Extractor" #t "ExtractorRich" #t
        "Refinery" #t "RefineryRich" #t
        "Assimilator" #t "AssimilatorRich" #t))

(define ZERG-FOUNDATION-BLDG-STR-SET
  (hash "Hatchery" #t "Extractor" #t "ExtractorRich" #t
        "SpawningPool" #t "RoachWarren" #t "BanelingNest" #t
        "EvolutionChamber" #t "HydraliskDen" #t "LurkerDen" #t "LurkerDenMP" #t
        "Spire" #t "InfestationPit" #t "UltraliskCavern" #t
        "NydusNetwork" #t "SpineCrawler" #t "SpineCrawlerUprooted" #t
        "SporeCrawler" #t "SporeCrawlerUprooted" #t))

(define PRIMARY-PROD-STR-SET
  (hash "Barracks" #t "BarracksFlying" #t
        "Gateway" #t "WarpGate" #t
        "SpawningPool" #t))

(define TECH-PROD-STR-SET
  (hash "Factory" #t "FactoryFlying" #t
        "Starport" #t "StarportFlying" #t
        "RoboticsFacility" #t "Stargate" #t
        "RoachWarren" #t "BanelingNest" #t
        "HydraliskDen" #t "LurkerDen" #t "LurkerDenMP" #t
        "Spire" #t "GreaterSpire" #t "UltraliskCavern" #t))

(define T2-EVIDENCE-STR-SET
  (hash "Lair" #t "Hive" #t "HydraliskDen" #t "LurkerDen" #t "LurkerDenMP" #t
        "Spire" #t "InfestationPit" #t "NydusNetwork" #t "Hydralisk" #t "HydraliskBurrowed" #t
        "Mutalisk" #t "Corruptor" #t "Infestor" #t "InfestorBurrowed" #t
        "SwarmHostMP" #t "SwarmHostBurrowed" #t "Overseer" #t "OverseerSiegeMode" #t
        "Factory" #t "FactoryFlying" #t "Starport" #t "StarportFlying" #t "Armory" #t
        "GhostAcademy" #t "SiegeTank" #t "SiegeTankSieged" #t "Cyclone" #t "WidowMine" #t
        "WidowMineBurrowed" #t "Hellion" #t "HellionTank" #t "Medivac" #t "VikingFighter" #t
        "VikingAssault" #t "Liberator" #t "LiberatorAG" #t "Banshee" #t "Raven" #t "Ghost" #t
        "TwilightCouncil" #t "RoboticsFacility" #t "Stargate" #t
        "Immortal" #t "WarpPrism" #t "WarpPrismPhasing" #t "Observer" #t
        "Phoenix" #t "Oracle" #t "VoidRay" #t))

(define T3-EVIDENCE-STR-SET
  (hash "Hive" #t "GreaterSpire" #t "UltraliskCavern" #t
        "Ultralisk" #t "UltraliskBurrowed" #t "BroodLord" #t "BroodLordCocoon" #t "Viper" #t
        "LurkerMP" #t "LurkerMPBurrowed" #t "LurkerMPEgg" #t
        "FusionCore" #t "Battlecruiser" #t "Thor" #t "ThorAP" #t
        "RoboticsBay" #t "FleetBeacon" #t "TemplarArchive" #t "DarkShrine" #t
        "Colossus" #t "Disruptor" #t "HighTemplar" #t "DarkTemplar" #t "Archon" #t
        "Carrier" #t "Tempest" #t "Mothership" #t))

(define ALL-STRUCTURE-STR-SET
  (hash "Hatchery" #t "Lair" #t "Hive" #t
        "CommandCenter" #t "CommandCenterFlying" #t "OrbitalCommand" #t "OrbitalCommandFlying" #t "PlanetaryFortress" #t
        "Nexus" #t
        "Extractor" #t "ExtractorRich" #t "Refinery" #t "RefineryRich" #t "Assimilator" #t "AssimilatorRich" #t
        "SpawningPool" #t "RoachWarren" #t "BanelingNest" #t "EvolutionChamber" #t
        "HydraliskDen" #t "LurkerDen" #t "LurkerDenMP" #t "Spire" #t "GreaterSpire" #t
        "InfestationPit" #t "UltraliskCavern" #t "NydusNetwork" #t "NydusCanal" #t "NydusWorm" #t
        "SpineCrawler" #t "SpineCrawlerUprooted" #t "SporeCrawler" #t "SporeCrawlerUprooted" #t
        "SupplyDepot" #t "SupplyDepotLowered" #t "Barracks" #t "BarracksFlying" #t
        "Factory" #t "FactoryFlying" #t "Starport" #t "StarportFlying" #t
        "EngineeringBay" #t "Armory" #t "Bunker" #t "MissileTurret" #t "SensorTower" #t
        "GhostAcademy" #t "FusionCore" #t
        "BarracksTechLab" #t "BarracksReactor" #t "FactoryTechLab" #t "FactoryReactor" #t
        "StarportTechLab" #t "StarportReactor" #t "TechLab" #t "Reactor" #t
        "Pylon" #t "PylonOvercharged" #t "Gateway" #t "WarpGate" #t "CyberneticsCore" #t
        "Forge" #t "PhotonCannon" #t "ShieldBattery" #t "TwilightCouncil" #t
        "RoboticsFacility" #t "RoboticsBay" #t "Stargate" #t "FleetBeacon" #t
        "TemplarArchive" #t "DarkShrine" #t))

;; Excluded from combat army value: workers, Overlords/Overseers/Observers, and free summons/eggs/dummies
(define EXCLUDED-FROM-ARMY-STR-SET
  (hash "Drone" #t "DroneBurrowed" #t "SCV" #t "Probe" #t "MULE" #t
        "Overlord" #t "OverlordCocoon" #t "OverlordTransport" #t "TransportOverlordCocoon" #t
        "Overseer" #t "OverseerSiegeMode" #t "Observer" #t "ObserverSiegeMode" #t
        "Larva" #t "Egg" #t "Cocoon" #t
        "LocustMP" #t "LocustMPFlying" #t "LocustMPPrecursor" #t
        "Broodling" #t "BroodlingEscort" #t "Interceptor" #t "AutoTurret" #t
        "PointDefenseDrone" #t "ForceField" #t "OracleStasisTrap" #t
        "Changeling" #t "ChangelingZealot" #t "ChangelingMarine" #t
        "ChangelingMarineShield" #t "ChangelingZergling" #t "ChangelingZerglingWings" #t
        "CreepTumor" #t "CreepTumorBurrowed" #t "CreepTumorQueen" #t
        "DisruptorPhased" #t "KD8Charge" #t "ParasiticBombDummy" #t
        "RavagerCorrosiveBileMissile" #t "AdeptPhaseShift" #t))

(define COMBAT-COCOON-STR-SET
  (hash "BanelingCocoon" #t "RavagerCocoon" #t "LurkerMPEgg" #t "LurkerEgg" #t "BroodLordCocoon" #t))

(define AIR-VISION-STR-SET
  (hash "Overlord" #t "OverlordTransport" #t "Overseer" #t "OverseerSiegeMode" #t
        "Observer" #t "ObserverSiegeMode" #t "Mutalisk" #t "Corruptor" #t "BroodLord" #t "Viper" #t
        "VikingFighter" #t "Medivac" #t "Liberator" #t "LiberatorAG" #t "Raven" #t "Banshee" #t "Battlecruiser" #t
        "Phoenix" #t "Oracle" #t "VoidRay" #t "Carrier" #t "Tempest" #t "Mothership" #t "WarpPrism" #t))

(define PROXY-BLDG-CANDIDATES
  (hash "Barracks" #t "Factory" #t "Starport" #t "Bunker" #t
        "Gateway" #t "RoboticsFacility" #t "Stargate" #t "PhotonCannon" #t "ShieldBattery" #t
        "SpawningPool" #t "RoachWarren" #t "SpineCrawler" #t "NydusCanal" #t "NydusWorm" #t))

(define (dummy-or-neutral-utype? ut)
  (or (string=? ut "")
      (string-prefix? ut "Beacon")
      (string-contains? ut "Dummy")
      (string-contains? ut "Mineral")
      (string-contains? ut "Vespene")
      (string-contains? ut "Geyser")
      (string-contains? ut "Destructible")
      (string-contains? ut "Unbuildable")
      (string-contains? ut "Critter")
      (string-contains? ut "XelNaga")))

(define (tracker-str->canon-sym u-str)
  (cond
    [(string=? u-str "SCV") 'scv]
    [(string=? u-str "HellionTank") 'hellbat]
    [(string=? u-str "LurkerMP") 'lurker-mp]
    [(string=? u-str "LurkerMPBurrowed") 'lurker-mp-burrowed]
    [(string=? u-str "LurkerMPEgg") 'lurker-mp-egg]
    [(string=? u-str "LurkerDenMP") 'lurker-den]
    [(string=? u-str "SwarmHostMP") 'swarm-host]
    [(string=? u-str "ThorAP") 'thor-ap]
    [(string=? u-str "LiberatorAG") 'liberator-ag]
    [(string=? u-str "WarpGate") 'warp-gate]
    [(string=? u-str "SiegeTankSieged") 'siege-tank-sieged]
    [(string=? u-str "VikingFighter") 'viking-fighter]
    [(string=? u-str "VikingAssault") 'viking-assault]
    [(string=? u-str "SupplyDepotLowered") 'supply-depot-lowered]
    [(string=? u-str "BarracksTechLab") 'barracks-techlab]
    [(string=? u-str "FactoryTechLab") 'factory-techlab]
    [(string=? u-str "StarportTechLab") 'starport-techlab]
    [else
     (define s (if (and (> (string-length u-str) 2) (string-suffix? u-str "MP"))
                   (substring u-str 0 (- (string-length u-str) 2))
                   u-str))
     (define len (string-length s))
     (define rev-chars
       (for/fold ([acc '()]) ([i (in-range len)])
         (define ch (string-ref s i))
         (define prev (and (> i 0) (string-ref s (sub1 i))))
         (define sep?
           (and prev
                (char-upper-case? ch)
                (or (char-lower-case? prev)
                    (and (< (add1 i) len) (char-lower-case? (string-ref s (add1 i)))))))
         (define lo (char-downcase ch))
         (if sep? (cons lo (cons #\- acc)) (cons lo acc))))
     (string->symbol (list->string (reverse rev-chars)))]))

(define UNIT-COST-CACHE (make-hash))

;; Returns `(vector is-combat? min-cost gas-cost weighted-val unweighted-val clade-idx)`
;; where clade-idx in 0..4 corresponds to:
;;   0: bio-light, 1: armored-mech-robo, 2: splash-siege, 3: flyer-harass, 4: capital-air
(define (lookup-tracker-unit-spec u-str)
  (or (hash-ref UNIT-COST-CACHE u-str #f)
      (let* ([sym (tracker-str->canon-sym u-str)]
             [is-struct? (hash-has-key? ALL-STRUCTURE-STR-SET u-str)]
             [excluded? (or is-struct?
                            (hash-has-key? EXCLUDED-FROM-ARMY-STR-SET u-str)
                            (dummy-or-neutral-utype? u-str))]
             [cpair (or (sc2-unit-total-cost-pair-opt sym) (cons 0 0))]
             [m (to-fl (car cpair))]
             [g (to-fl (cdr cpair))]
             [w-val (fl+ m (fl* 1.5 g))]
             [unw-val (fl+ m g)]
             [is-combat? (and (not excluded?) (fl> w-val 0.0))]
             [clade-idx
              (cond
                [(memq sym '(battlecruiser carrier tempest brood-lord broodlord brood-lord-cocoon mothership)) 4]
                [(memq sym '(banshee viking viking-fighter liberator liberator-ag raven medivac
                             oracle phoenix void-ray voidray warp-prism warp-prism-phasing
                             mutalisk corruptor viper)) 3]
                [(memq sym '(siege-tank siege-tank-sieged widow-mine widow-mine-burrowed
                             colossus disruptor high-templar archon
                             baneling baneling-burrowed baneling-cocoon
                             lurker lurker-mp lurker-burrowed lurker-mp-burrowed lurker-egg lurker-mp-egg
                             infestor infestor-burrowed)) 2]
                [(memq sym '(hellion hellbat hellion-tank cyclone thor thor-ap viking-assault
                             stalker sentry immortal
                             roach roach-burrowed ravager ravager-burrowed ravager-cocoon
                             ultralisk ultralisk-burrowed swarm-host swarm-host-mp swarm-host-burrowed)) 1]
                [else 0])]
             [rec (vector is-combat? m g w-val unw-val clade-idx)])
        (hash-set! UNIT-COST-CACHE u-str rec)
        rec)))

;; Count completed research for the opponent model, including upgrades the
;; bot can infer directly from a Warp Gate, burrowing or Overlord speed.
;; Tracker identifiers can differ from ability names across balance patches.
(define (combat-upgrade-event-str? upg)
  (or (regexp-match? #px"^(?:Protoss|Terran|Zerg)[A-Za-z]*(?:Weapons|Armors|Shields|Plating)Level[1-3]$" upg)
      (case upg
        [("Stimpack" "ShieldWall" "CombatShield" "PunisherGrenades" "ConcussiveShells"
          "HighCapacityBarrels" "InfernalPreIgniter" "DrillClaws" "DrillingClaws"
          "SmartServos" "BansheeCloak" "BansheeSpeed" "PersonalCloaking"
          "BattlecruiserEnableSpecializations" "CycloneLockOnDamageUpgrade"
          "HiSecAutoTracking" "TerranBuildingArmor" "LiberatorAGRangeUpgrade"
          "InterferenceMatrix" "MedivacCaduceusReactor" "MedivacIncreaseSpeedBoost"
          "HurricaneThrusters" "RavenCorvidReactor"
          "zerglingmovementspeed" "zerglingattackspeed" "overlordspeed" "Burrow"
          "GlialReconstitution" "TunnelingClaws" "CentrificalHooks" "CentrifugalHooks"
          "EvolveGroovedSpines" "GroovedSpines" "EvolveMuscularAugments" "MuscularAugments"
          "DiggingClaws" "AdaptiveTalons" "LurkerRange" "ChitinousPlating"
          "AnabolicSynthesis" "NeuralParasite" "Frenzy" "MicrobialShroud" "AmorphousArmorCloud"
          "WarpGateResearch" "Charge" "BlinkTech" "Blink" "DarkTemplarBlinkUpgrade"
          "AdeptPiercingAttack" "ResonatingGlaives" "PsiStormTech" "PsiStorm"
          "ExtendedThermalLance" "GraviticDrive" "AnionPulseCrystals" "PhoenixRangeUpgrade"
          "FluxVanes" "VoidRaySpeedUpgrade" "TempestGroundAttackUpgrade") #t]
        [else #f])))

(module+ test
  (require rackunit)
  (for ([name '("WarpGateResearch" "Burrow" "overlordspeed" "CentrificalHooks"
                "CentrifugalHooks" "InterferenceMatrix" "TerranBuildingArmor"
                "LiberatorAGRangeUpgrade" "HurricaneThrusters" "VoidRaySpeedUpgrade"
                "PhoenixRangeUpgrade" "MedivacCaduceusReactor" "TempestGroundAttackUpgrade"
                "Frenzy" "ProtossShieldsLevel1" "TerranVehicleAndShipArmorsLevel3"
                "ZergFlyerWeaponsLevel2" "EvolveGroovedSpines" "Stimpack")])
    (check-true (combat-upgrade-event-str? name) name))
  (for ([name '("" "SprayZerg" "RewardDance" "GameHeart" "GhostAlternate"
                "ObserverGraviticBooster" "SprayBattlecruiser" "BansheeSkin"
                "ProtossShieldsLevel0" "TerranInfantryWeaponsLevel1Reward")])
    (check-false (combat-upgrade-event-str? name) name)))

(define (optimal-nat-and-third-sec enemy-race our-race)
  (case enemy-race
    [(Protoss)
     (case our-race
       [(Protoss) (values 117.7 348.4)]
       [(Terran)  (values 88.2  244.9)]
       [else      (values 84.6  241.9)])]
    [(Terran)
     (case our-race
       [(Protoss) (values 99.4  350.3)]
       [(Terran)  (values 106.0 377.1)]
       [else      (values 98.4  252.5)])]
    [else
     (case our-race
       [(Protoss) (values 47.6  157.5)]
       [(Terran)  (values 45.3  147.2)]
       [else      (values 46.5  153.6)])]))

;; -----------------------------------------------------------------------------
;; 3. Replay Discovery & Strict Disjoint 80/20 Split
;; -----------------------------------------------------------------------------

(define DEFAULT-PRO-CORPUS-DIR "/home/sjaconette/repos/mothman-sc2-bot/replays/pro_corpus")
(define DEFAULT-LADDER-DIRS
  '("/home/sjaconette/repos/mothman-sc2-bot/replays/mothman_corpus"
    "/tmp/prod_replays_dec02"
    "/tmp/prod_replays_dec03"
    "/tmp/prod_replays_dec04"
    "/tmp/prod_replays_dec05"
    "/tmp/prod_replays_w29"
    "/tmp/prod_replays_w30"
    "/tmp/prod_replays_w31"
    "/tmp/prod_replays_w32"
    "/tmp/prod_replays_w32/run_47619401471"
    "/tmp/prod_replays_w33"
    "/tmp/prod_replays_w33_morning"
    "/tmp/prod_replays_w34"
    "/tmp/prod_replays_w35"
    "/tmp/prod_replays_w36"
    "/tmp/prod_replays_w37"
    "/tmp/prod_replays_w38"
    "/tmp/prod_replays_w38_full"
    "/tmp/prod_replays_w39"
    "/tmp/prod_replays_w40"
    "/tmp/prod_replays_w41"
    "/tmp/prod_replays_w41_merged"
    "/tmp/prod_replays_w41_rr"
    "/tmp/prod_replays_w42"
    "/tmp/prod_replays_w42_rr"
    "/tmp/prod_replays_w43"
    "/tmp/prod_replays_w44"
    "/tmp/prod_replays_w44_fresh"
    "/tmp/prod_replays_w45"
    "/tmp/prod_replays_w46"
    "/tmp/w46_audit/ranked_replays"
    "/tmp/w47_audit/replays_bundle"
    "/tmp/w47_audit/replays_bundle_w46"
    "/tmp/w47_audit/replays_bundle_zc2"
    "/tmp/w47_audit/w45_ranked_all12"
    "/tmp/w47_audit/w46_smoke"
    "/tmp/w48_audit/replays_bundle"
    "/tmp/w48_audit/stage_w44_46"
    "/tmp/w49_audit/replays_bundle_full"
    "/tmp/w50_audit/replays_bundle"
    "/tmp/w50_audit/w48_reps"
    "/tmp/w50_audit/w49_reps"
    "/tmp/w51_audit/replays_bundle_full"
    "/tmp/w51_audit/w49_reps"
    "/tmp/w51_audit/w50_reps"
    "/tmp/w52_audit/replays_bundle"
    "/tmp/w52_audit/replays_bundle_fresh"
    "/tmp/w52_audit/w50_played_reps"
    "/tmp/w52_audit/w50_reps"
    "/tmp/w53_audit/replays_bundle"
    "/tmp/w53_audit/w51_reps"))

(define (replay-content-fingerprint path)
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (define sz (file-size path))
    (and (> sz 32)
         (call-with-input-file path
           (lambda (in)
             (string-append (number->string sz) ":" (bytes->hex-string (sha1-bytes in))))))))

(define (canonical-game-id-for-path path cohort-sym)
  (define bn (path->string (file-name-from-path path)))
  (cond
    [(eq? cohort-sym 'ladder-arena)
     (define m (regexp-match #rx"^([0-9]+)_" bn))
     (if m
         (string-append "match:" (cadr m))
         (string-append "ladder:" bn))]
    [else
     (string-append "pro:" bn)]))

;; Deterministic 80% train / 20% held-out validation split on `game-id`.
;; Explicitly pins `match:5176680` and `match:5176681` into the 20% held-out
;; validation split so audit metrics on those games have zero training leakage.
(define (is-held-out-val-game? game-id)
  (cond
    [(or (string=? game-id "match:5176680")
         (string=? game-id "match:5176681"))
     #t]
    [else
     (define h (bytes-ref (sha1-bytes (open-input-string game-id)) 0))
     (< (modulo h 5) 1)]))

(define (collect-sc2replay-files-rec root-dir)
  (if (not (directory-exists? root-dir))
      '()
      (for/list ([p (in-directory root-dir)]
                 #:when (and (file-exists? p)
                             (string-suffix? (path->string p) ".SC2Replay")))
        p)))

;; Returns list of `(vector game-id cohort-sym path)` deduplicated by BOTH `game-id`
;; and binary content fingerprint.
(define (discover-all-owm-replays
         #:pro-dir [pro-dir DEFAULT-PRO-CORPUS-DIR]
         #:ladder-dirs [ladder-dirs DEFAULT-LADDER-DIRS])
  (define seen-game-ids (make-hash))
  (define seen-fingerprints (make-hash))
  (define entries '())

  (define (try-add! p cohort-sym)
    (define bn (path->string (file-name-from-path p)))
    (unless (or (string-prefix? bn "sc2replays_")
                (string-contains? bn "battlepoker")
                (string-contains? bn "Archon")
                (string-contains? bn "AFK")
                (string-contains? bn "Division_By_Zero"))
      (define gid (canonical-game-id-for-path p cohort-sym))
      (unless (hash-has-key? seen-game-ids gid)
        (define fp (replay-content-fingerprint p))
        (when (and fp (not (hash-has-key? seen-fingerprints fp)))
          (hash-set! seen-game-ids gid #t)
          (hash-set! seen-fingerprints fp #t)
          (set! entries (cons (vector gid cohort-sym p) entries))))))

  (when (directory-exists? pro-dir)
    (define pro-paths
      (sort (directory-list pro-dir #:build? #t)
            (lambda (a b) (string<? (path->string a) (path->string b)))))
    (for ([p (in-list pro-paths)]
          #:when (and (file-exists? p) (string-suffix? (path->string p) ".SC2Replay")))
      (try-add! p 'pro-corpus)))

  (for ([ld (in-list ladder-dirs)]
        #:when (directory-exists? ld))
    ;; Prefer `raw/`, `raw_dl/`, and `aiarena-replays/` first, then `staged/`
    (for ([sub (in-list '("raw" "raw_dl" "aiarena-replays"))])
      (define raw-dir (build-path ld sub))
      (when (directory-exists? raw-dir)
        (for ([p (in-list (sort (collect-sc2replay-files-rec raw-dir)
                                (lambda (a b) (string<? (path->string a) (path->string b)))))])
          (try-add! p 'ladder-arena))))
    (for ([p (in-list (sort (collect-sc2replay-files-rec ld)
                            (lambda (a b) (string<? (path->string a) (path->string b)))))])
      (try-add! p 'ladder-arena)))

  (reverse entries))

;; -----------------------------------------------------------------------------
;; 4. Morph-Clean MPQ Tracker Ground Truth & Causal Fog-of-War Simulator
;; -----------------------------------------------------------------------------

(define (cluster-resource-pads pts)
  (let loop ([rem pts] [clusters '()])
    (if (null? rem)
        (map (lambda (cl)
               (define n (exact->inexact (max 1 (length cl))))
               (cons (/ (for/sum ([p (in-list cl)]) (car p)) n)
                     (/ (for/sum ([p (in-list cl)]) (cdr p)) n)))
             clusters)
        (let* ([pt (car rem)]
               [px (car pt)]
               [py (cdr pt)])
          (let find-c ([cs clusters] [acc '()])
            (cond
              [(null? cs)
               (loop (cdr rem) (cons (list pt) clusters))]
              [else
               (define cl (car cs))
               (define n (exact->inexact (length cl)))
               (define cx (/ (for/sum ([q (in-list cl)]) (car q)) n))
               (define cy (/ (for/sum ([q (in-list cl)]) (cdr q)) n))
               (if (<= (dist-xy px py cx cy) 14.0)
                   (loop (cdr rem) (append (reverse acc) (list (cons pt cl)) (cdr cs)))
                   (find-c (cdr cs) (cons cl acc)))]))))))

;; Only information recorded at the bot's observation frame may override
;; reconstructed vision. The replay's upgrade events are labels only.
(struct logged-scouting (bases gases) #:transparent)
(struct local-view (bot opponent frames) #:transparent)

(define (local-owm-samples path game-id bot opponent frames)
  (simulate-replay-causal-owm
   path game-id 'ladder-arena
   #:audit-frames (hash-keys frames)
   #:local (local-view bot opponent frames)))

;; Shared simulator core used for both training/val dataset extraction (`sample-step-sec = 14.0`)
;; and exact frame-level replay auditing (`audit-frames` list, e.g. #5176680 @ f=10752).
(define (simulate-replay-causal-owm
         rep-path game-id cohort-sym
         #:sample-step-sec [sample-step-sec 14.0]
         #:audit-frames [audit-frames #f]
         #:audit-bot-substr [audit-bot-substr #f]
         #:local [local #f])
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (define mpq (read-mpq-files rep-path #:filenames '("replay.details" "replay.tracker.events")))
    (and mpq
         (hash-has-key? mpq "replay.details")
         (hash-has-key? mpq "replay.tracker.events")
         (let ()
           (define-values (details _) (decode-versioned (hash-ref mpq "replay.details") 0))
           (define plist (if (hash? details) (hash-ref details 0 '()) '()))
           (define evs (decode-tracker-stream (hash-ref mpq "replay.tracker.events")))

           ;; Pass 1: Detect 1v1 LotV active PIDs, starting bases, map resource pads, and morph events
           (define start-xy (make-hasheqv))
           (define start-th-tag (make-hasheqv))
           (define rolled-race (make-hasheqv))
           (define f0-workers (make-hasheqv))
           (define setup-slot (make-hasheqv))
           (define f0-res-pts '())
           (define max-gl 0)

           (for ([ev (in-list evs)])
             (define gl (car ev))
             (define eid (cadr ev))
             (define pl (caddr ev))
             (when (> gl max-gl) (set! max-gl gl))
             (when (and (= eid 9) (hash? pl))
               (define pid (hash-ref pl 0 0))
               (define slt (hash-ref pl 3 #f))
               (when (and (exact-integer? pid) (exact-integer? slt))
                 (hash-set! setup-slot pid slt)))
             (when (and (<= gl 16) (= eid 1) (hash? pl))
               (define cp (hash-ref pl 3 0))
               (define ut (b->s (hash-ref pl 2 #"")))
               (define ux (to-fl (hash-ref pl 5 0)))
               (define uy (to-fl (hash-ref pl 6 0)))
               (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                        (hash-ref pl 1 0)))
               (cond
                 [(= cp 0)
                  (when (or (string-contains? ut "Mineral")
                            (string-contains? ut "Vespene")
                            (string-contains? ut "Geyser"))
                    (set! f0-res-pts (cons (cons ux uy) f0-res-pts)))]
                 [(and (exact-integer? cp) (> cp 0) (not (dummy-or-neutral-utype? ut)))
                  (when (member ut '("Hatchery" "CommandCenter" "Nexus"))
                    (hash-set! start-xy cp (cons ux uy))
                    (hash-set! start-th-tag cp tag))
                  (when (hash-has-key? WORKER-STR-SET ut)
                    (hash-update! f0-workers cp add1 0))
                  (cond
                    [(member ut '("Hatchery" "Drone")) (hash-set! rolled-race cp 'Zerg)]
                    [(member ut '("CommandCenter" "SCV")) (hash-set! rolled-race cp 'Terran)]
                    [(member ut '("Nexus" "Probe")) (hash-set! rolled-race cp 'Protoss)])])))

           (define active-pids
             (sort (for/list ([(cp _) (in-hash start-xy)]
                              #:when (and (>= (hash-ref f0-workers cp 0) 10)
                                          (memq (hash-ref rolled-race cp #f) '(Zerg Terran Protoss))))
                     cp)
                   <))
           (define dur-sec (/ (to-fl max-gl) 22.4))

           (and (= (length active-pids) 2)
                (<= (length plist) 12)
                (>= dur-sec 90.0)
                (let ()
                  (define pA (car active-pids))
                  (define pB (cadr active-pids))
                  (define (other-pid cp) (if (= cp pA) pB pA))
                  (define pid-name (make-hasheqv))
                  (for ([cp (in-list active-pids)])
                    (define slt (hash-ref setup-slot cp (sub1 cp)))
                    (define pinfo
                      (cond [(and (>= slt 0) (< slt (length plist))) (list-ref plist slt)]
                            [(and (>= (sub1 cp) 0) (< (sub1 cp) (length plist))) (list-ref plist (sub1 cp))]
                            [else #f]))
                    (hash-set! pid-name cp (if (hash? pinfo) (b->s (hash-ref pinfo 0 #"")) "")))

                  ;; Pre-collect Zerg building inits and Archon merges for 1-to-1 morph death filtering
                  (define zerg-bldg-inits (make-hasheqv (list (cons pA '()) (cons pB '()))))
                  (define archon-inits (make-hasheqv (list (cons pA '()) (cons pB '()))))
                  (for ([ev (in-list evs)])
                    (define gl (car ev))
                    (define eid (cadr ev))
                    (define pl (caddr ev))
                    (when (and (> gl 16) (hash? pl))
                      (case eid
                        [(6)
                         (define cp (hash-ref pl 3 0))
                         (define ut (b->s (hash-ref pl 2 #"")))
                         (define ux (to-fl (hash-ref pl 5 0)))
                         (define uy (to-fl (hash-ref pl 6 0)))
                         (when (memv cp active-pids)
                           (when (hash-has-key? ZERG-FOUNDATION-BLDG-STR-SET ut)
                             (hash-update! zerg-bldg-inits cp (lambda (l) (cons (vector gl ux uy #f) l))))
                           (when (string=? ut "Archon")
                             (hash-update! archon-inits cp (lambda (l) (cons (vector gl ux uy 2) l)))))]
                        [(1)
                         (define cp (hash-ref pl 3 0))
                         (define ut (b->s (hash-ref pl 2 #"")))
                         (define ux (to-fl (hash-ref pl 5 0)))
                         (define uy (to-fl (hash-ref pl 6 0)))
                         (when (and (memv cp active-pids) (string=? ut "Archon"))
                           (hash-update! archon-inits cp (lambda (l) (cons (vector gl ux uy 2) l))))])))

                  (define (consume-zerg-bldg-morph! cp gl dx dy)
                    (for/or ([rec (in-list (hash-ref zerg-bldg-inits cp '()))])
                      (and (not (vector-ref rec 3))
                           (<= (abs (- (vector-ref rec 0) gl)) 4)
                           (<= (dist-xy (vector-ref rec 1) (vector-ref rec 2) dx dy) 5.0)
                           (begin (vector-set! rec 3 #t) #t))))

                  (define (consume-archon-morph! cp gl dx dy)
                    (for/or ([rec (in-list (hash-ref archon-inits cp '()))])
                      (define rem-slots (vector-ref rec 3))
                      (and (> rem-slots 0)
                           (<= (abs (- (vector-ref rec 0) gl)) 4)
                           (<= (dist-xy (vector-ref rec 1) (vector-ref rec 2) dx dy) 5.0)
                           (begin (vector-set! rec 3 (sub1 rem-slots)) #t))))

                  ;; Map expansion pads per viewer `cp` (measuring enemy `qp`'s pads)
                  (define map-pads (cluster-resource-pads (reverse f0-res-pts)))
                  (define pads-by-viewer (make-hasheqv))
                  (for ([cp (in-list active-pids)])
                    (define qp (other-pid cp))
                    (define our-main (hash-ref start-xy cp))
                    (define en-main (hash-ref start-xy qp))
                    (define sorted-en
                      (sort (filter (lambda (pt)
                                      (define d-our (dist-xy (car pt) (cdr pt) (car our-main) (cdr our-main)))
                                      (define d-en  (dist-xy (car pt) (cdr pt) (car en-main) (cdr en-main)))
                                      (and (> d-our 16.0)
                                           (<= d-en (* 1.12 d-our))))
                                    map-pads)
                            <
                            #:key (lambda (pt) (dist-xy (car pt) (cdr pt) (car en-main) (cdr en-main)))))
                    (define non-main
                      (filter (lambda (pt)
                                (> (dist-xy (car pt) (cdr pt) (car en-main) (cdr en-main)) 14.0))
                              sorted-en))
                    (define nat-pt (and (pair? non-main) (car non-main)))
                    (define third-pt (and (pair? non-main) (pair? (cdr non-main)) (cadr non-main)))
                    (define pad-objs
                      (cons (sim-pad-entry (car en-main) (cdr en-main) #t #f #f 'confirmed-base 0.0 -999.0)
                            (for/list ([pt (in-list non-main)]
                                       [idx (in-naturals)])
                              (sim-pad-entry (car pt) (cdr pt)
                                             #f (= idx 0) (= idx 1)
                                             'unscouted -999.0 -999.0))))
                    (hash-set! pads-by-viewer cp pad-objs))

                  (define rush-dist
                    (flmax 35.0 (dist-xy (car (hash-ref start-xy pA)) (cdr (hash-ref start-xy pA))
                                         (car (hash-ref start-xy pB)) (cdr (hash-ref start-xy pB)))))

                  ;; Pass 2: Chronological simulation
                  (define live-units (make-hasheqv))
                  (define idx->tag (make-hasheqv))
                  (define latest-stats (make-hasheqv))
                  (define true-upgs (make-hasheqv (list (cons pA 0) (cons pB 0))))
                  (define seen-enemy-upgs (make-hasheqv (list (cons pA 0) (cons pB 0))))
                  (define scouted-main-by-pid (make-hasheqv (list (cons pA #f) (cons pB #f))))
                  (define last-home-seen-sec (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))
                  (define last-combat-seen-sec (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))
                  (define obs-nat-start-sec (make-hasheqv (list (cons pA #f) (cons pB #f))))
                  (define obs-third-start-sec (make-hasheqv (list (cons pA #f) (cons pB #f))))
                  (define early-aggro-latch (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))

                  ;; Morph-clean cumulative losses & confirmed kills
                  (define own-res-lost (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))
                  (define conf-enemy-res-killed (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))
                  (define conf-enemy-wk-killed (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))
                  (define conf-enemy-struct-killed (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))

                  ;; Causal enemy memories per viewer `cp`:
                  ;;   `seen-units`: etag -> (vector ut w-val unw-val is-wk? last-seen-sec)
                  ;;   `seen-bldgs`: etag -> (vector ut ex ey init-sec ready-sec is-start-th? last-seen-sec)
                  (define seen-units-by-pid (make-hasheqv (list (cons pA (make-hasheqv)) (cons pB (make-hasheqv)))))
                  (define seen-bldgs-by-pid (make-hasheqv (list (cons pA (make-hasheqv)) (cons pB (make-hasheqv)))))

                  (define last-sample-sec (make-hasheqv (list (cons pA -999.0) (cons pB -999.0))))
                  (define samples-out '())

                  ;; Optional exact-frame audit mode
                  (define target-audit-pid
                    (for/first ([cp (in-list active-pids)]
                                #:when
                                (if local
                                    (and (string=? (hash-ref pid-name cp) (local-view-bot local))
                                         (string-ci=? (hash-ref pid-name (other-pid cp))
                                                      (local-view-opponent local)))
                                    (and audit-bot-substr
                                         (string-contains? (string-downcase (hash-ref pid-name cp))
                                                           (string-downcase audit-bot-substr)))))
                      cp))
                  (define pending-audit-frames
                    (if (and audit-frames target-audit-pid)
                        (sort (if local
                                  ;; Apply the same warmup and end exclusion as regular training.
                                  (filter (lambda (f) (<= 35.0 (/ f 22.4) (- dur-sec 12.0)))
                                          audit-frames)
                                  audit-frames)
                              <)
                        '()))
                  (define audit-results '())

                  ;; Deterministic per-(game, player) flag for periodic scout-glimpse vision
                  ;; (reflecting unhurt Overlord/Observer/Reaper/Adept/Scan scouts omitted from eid=8;
                  ;; kept off on 40% of training/val trajectories so pure blind fog is equally trained).
                  (define scout-glimpse-enabled? (make-hasheqv))
                  (for ([cp (in-list active-pids)])
                    (define hb (bytes-ref (sha1-bytes (open-input-string (format "~a:~a" game-id cp))) 1))
                    (hash-set! scout-glimpse-enabled? cp
                               (and (not local) (or (and audit-frames #t) (< (modulo hb 10) 6)))))

                  ;; Helper to build friendly vision emitters for `cp` right now
                  (define (get-ally-vision-pts cp [cur-sec -1.0])
                    (define has-scout-cap? #f)
                    (define base-pts
                      (for/list ([lu (in-hash-values live-units)]
                                 #:when (and (= (sim-live-unit-pid lu) cp)
                                             (sim-live-unit-ready? lu)))
                        (define ut (sim-live-unit-utype lu))
                        (when (or (hash-has-key? AIR-VISION-STR-SET ut)
                                  (member ut '("OrbitalCommand" "Reaper" "Adept" "Zergling")))
                          (set! has-scout-cap? #t))
                        (define vr
                          (if (or (hash-has-key? TH-STR-SET ut)
                                  (hash-has-key? AIR-VISION-STR-SET ut))
                              11.5
                              9.5))
                        (vector (sim-live-unit-x lu) (sim-live-unit-y lu) vr)))
                    (if (and has-scout-cap?
                             (hash-ref scout-glimpse-enabled? cp #f)
                             (or (and (>= cur-sec 72.0) (<= cur-sec 92.0))
                                 (and (>= cur-sec 195.0) (<= cur-sec 215.0))
                                 (and (>= cur-sec 295.0) (<= cur-sec 315.0))))
                        (let* ([qp (other-pid cp)]
                               [em (hash-ref start-xy qp)]
                               [pads (hash-ref pads-by-viewer cp)]
                               [nat-pd (findf sim-pad-entry-is-enemy-nat? pads)]
                               [extra1 (vector (car em) (cdr em) 12.0)]
                               [extra2 (if nat-pd
                                           (list extra1 (vector (sim-pad-entry-x nat-pd)
                                                                (sim-pad-entry-y nat-pd) 11.0))
                                           (list extra1))])
                          (append extra2 base-pts))
                        base-pts))

                  (define (pt-in-vision? av-pts px py)
                    (for/or ([av (in-list av-pts)])
                      (define ax (vector-ref av 0))
                      (define ay (vector-ref av 1))
                      (define vr (vector-ref av 2))
                      (and (<= (abs (- px ax)) vr)
                           (<= (abs (- py ay)) vr)
                           (<= (dist-xy px py ax ay) vr))))

                  ;; Snapshot causal features + exact ground truth for viewer `cp` at `(cur-gl, cur-sec)`
                  (define (capture-snapshot-for-pid cp cur-gl cur-sec)
                    (define qp (other-pid cp))
                    (define our-r (hash-ref rolled-race cp))
                    (define en-r (hash-ref rolled-race qp))
                    (define our-main (hash-ref start-xy cp))
                    (define en-main (hash-ref start-xy qp))
                    (define av-pts (get-ally-vision-pts cp cur-sec))

                    ;; 1. Friendly exact state AND enemy ground-truth state
                    (define our-workers 0.0)
                    (define our-th-pts '())
                    (define our-army-w 0.0)

                    (define true-en-workers 0.0)
                    (define true-en-th-pts '())
                    (define true-en-gases 0.0)
                    (define true-en-army-w 0.0)
                    (define true-en-army-unw 0.0)
                    (define true-clade-vals (make-flvector 5 0.0))

                    ;; Refresh causal enemy observations from current friendly vision
                    (define seen-u-ht (hash-ref seen-units-by-pid cp))
                    (define seen-b-ht (hash-ref seen-bldgs-by-pid cp))
                    (define vis-army-w 0.0)
                    (define vis-army-unw 0.0)
                    (define live-en-th-pts '())

                    (for ([(tag lu) (in-hash live-units)])
                      (define upid (sim-live-unit-pid lu))
                      (define ut (sim-live-unit-utype lu))
                      (define ux (sim-live-unit-x lu))
                      (define uy (sim-live-unit-y lu))
                      (define rdy? (sim-live-unit-ready? lu))
                      (cond
                        [(= upid cp)
                         (when (and rdy? (hash-has-key? WORKER-STR-SET ut))
                           (set! our-workers (fl+ our-workers 1.0)))
                         (when (hash-has-key? TH-STR-SET ut)
                           (unless (for/or ([p (in-list our-th-pts)])
                                     (<= (dist-xy ux uy (car p) (cdr p)) 13.0))
                             (set! our-th-pts (cons (cons ux uy) our-th-pts))))
                         (define spec (lookup-tracker-unit-spec ut))
                         (when (and (or rdy? (hash-has-key? COMBAT-COCOON-STR-SET ut))
                                    (vector-ref spec 0))
                           (set! our-army-w (fl+ our-army-w (vector-ref spec 3))))]

                        [(= upid qp)
                         ;; Ground truth for opponent `qp`
                         (when (and rdy? (hash-has-key? WORKER-STR-SET ut))
                           (set! true-en-workers (fl+ true-en-workers 1.0)))
                         (when (hash-has-key? TH-STR-SET ut)
                           (set! live-en-th-pts (cons (cons ux uy) live-en-th-pts))
                           (unless (for/or ([p (in-list true-en-th-pts)])
                                     (<= (dist-xy ux uy (car p) (cdr p)) 13.0))
                             (set! true-en-th-pts (cons (cons ux uy) true-en-th-pts))))
                         (when (hash-has-key? GAS-STR-SET ut)
                           (set! true-en-gases (fl+ true-en-gases 1.0)))
                         (define spec (lookup-tracker-unit-spec ut))
                         (when (and (or rdy? (hash-has-key? COMBAT-COCOON-STR-SET ut))
                                    (vector-ref spec 0))
                           (define uw (vector-ref spec 3))
                           (define uunw (vector-ref spec 4))
                           (define cidx (vector-ref spec 5))
                           (set! true-en-army-w (fl+ true-en-army-w uw))
                           (set! true-en-army-unw (fl+ true-en-army-unw uunw))
                           (flvector-set! true-clade-vals cidx
                                          (fl+ (flvector-ref true-clade-vals cidx) uw)))

                         ;; Causal vision check for `cp`
                         (when (pt-in-vision? av-pts ux uy)
                           (cond
                             [(hash-has-key? ALL-STRUCTURE-STR-SET ut)
                              (define isec (/ (to-fl (sim-live-unit-init-gl lu)) 22.4))
                              (define rsec (sim-live-unit-done-sec lu))
                              (hash-set! seen-b-ht tag
                                         (vector ut ux uy isec rsec (sim-live-unit-is-start-th? lu) cur-sec))
                              ;; Detect proxy building or early pool causally
                              (when (and (<= cur-sec 240.0)
                                         (hash-has-key? PROXY-BLDG-CANDIDATES ut)
                                         (> (dist-xy ux uy (car en-main) (cdr en-main)) (* 0.45 rush-dist)))
                                (hash-set! early-aggro-latch cp
                                           (flmax (hash-ref early-aggro-latch cp 0.0) 0.90)))
                              (when (and (string=? ut "SpawningPool") (<= isec 36.0))
                                (hash-set! early-aggro-latch cp
                                           (flmax (hash-ref early-aggro-latch cp 0.0) 0.85)))]
                             [else
                              (define is-wk? (hash-has-key? WORKER-STR-SET ut))
                              (define is-cmb? (vector-ref spec 0))
                              (when (or is-wk? is-cmb?)
                                (hash-set! seen-u-ht tag
                                           (vector ut (vector-ref spec 3) (vector-ref spec 4) is-wk? cur-sec)))
                              (when is-cmb?
                                (set! vis-army-w (fl+ vis-army-w (vector-ref spec 3)))
                                (set! vis-army-unw (fl+ vis-army-unw (vector-ref spec 4)))
                                (hash-set! last-combat-seen-sec cp cur-sec)
                                (when (and (<= cur-sec 190.0)
                                           (<= (dist-xy ux uy (car our-main) (cdr our-main)) 38.0))
                                  (hash-set! early-aggro-latch cp
                                             (flmax (hash-ref early-aggro-latch cp 0.0) 0.82))))]))]))

                    ;; Purge remembered enemy buildings whose footprint is currently in friendly vision
                    ;; if the building tag is no longer alive (canceled or killed earlier in fog)
                    (for ([btag (in-list (hash-keys seen-b-ht))])
                      (unless (hash-has-key? live-units btag)
                        (define brec (hash-ref seen-b-ht btag))
                        (when (pt-in-vision? av-pts (vector-ref brec 1) (vector-ref brec 2))
                          (hash-remove! seen-b-ht btag))))

                    ;; Update pad beliefs for `cp`
                    (define pads (hash-ref pads-by-viewer cp))
                    (for ([pd (in-list pads)])
                      (define px (sim-pad-entry-x pd))
                      (define py (sim-pad-entry-y pd))
                      (when (pt-in-vision? av-pts px py)
                        (set-sim-pad-entry-last-seen-sec! pd cur-sec)
                        (when (sim-pad-entry-is-enemy-main? pd)
                          (hash-set! scouted-main-by-pid cp #t)
                          (hash-set! last-home-seen-sec cp cur-sec))
                        (when (sim-pad-entry-is-enemy-nat? pd)
                          (hash-set! last-home-seen-sec cp cur-sec))
                        (define has-th?
                          (for/or ([tp (in-list live-en-th-pts)])
                            (<= (dist-xy px py (car tp) (cdr tp)) 13.0)))
                        (cond
                          [has-th?
                           (set-sim-pad-entry-state! pd 'confirmed-base)
                           (when (and (sim-pad-entry-is-enemy-nat? pd)
                                      (not (hash-ref obs-nat-start-sec cp #f)))
                             ;; Find matching TH init-sec in seen-b-ht
                             (for ([brec (in-hash-values seen-b-ht)])
                               (when (and (hash-has-key? TH-STR-SET (vector-ref brec 0))
                                          (<= (dist-xy px py (vector-ref brec 1) (vector-ref brec 2)) 13.0))
                                 (hash-set! obs-nat-start-sec cp (vector-ref brec 3)))))
                           (when (and (sim-pad-entry-is-enemy-third? pd)
                                      (not (hash-ref obs-third-start-sec cp #f)))
                             (for ([brec (in-hash-values seen-b-ht)])
                               (when (and (hash-has-key? TH-STR-SET (vector-ref brec 0))
                                          (<= (dist-xy px py (vector-ref brec 1) (vector-ref brec 2)) 13.0))
                                 (hash-set! obs-third-start-sec cp (vector-ref brec 3)))))]
                          [else
                           (set-sim-pad-entry-state! pd 'confirmed-empty)
                           (set-sim-pad-entry-last-cleared-sec! pd cur-sec)
                           (when (sim-pad-entry-is-enemy-nat? pd)
                             (hash-set! obs-nat-start-sec cp #f))
                           (when (sim-pad-entry-is-enemy-third? pd)
                             (hash-set! obs-third-start-sec cp #f))])))

                    ;; Aggregate causally remembered structures
                    (define scouted-main? (hash-ref scouted-main-by-pid cp #f))
                    (define seen-th-pts '())
                    (define macro-hatch-cnt 0.0)
                    (define conf-gases 0.0)
                    (define dep-gas-est 0.0)
                    (define seen-prim-prod 0.0)
                    (define seen-tech-prod 0.0)
                    (define seen-zerg-found 0.0)
                    (define t2-seen? #f)
                    (define t3-seen? #f)

                    (for ([brec (in-hash-values seen-b-ht)])
                      (define but (vector-ref brec 0))
                      (define bx (vector-ref brec 1))
                      (define by (vector-ref brec 2))
                      (define rsec (vector-ref brec 4))
                      (define start-th? (vector-ref brec 5))
                      (define lsec (vector-ref brec 6))
                      (when (and (hash-has-key? ZERG-FOUNDATION-BLDG-STR-SET but)
                                 (not start-th?))
                        (set! seen-zerg-found (fl+ seen-zerg-found 1.0)))
                      (when (hash-has-key? T2-EVIDENCE-STR-SET but) (set! t2-seen? #t))
                      (when (hash-has-key? T3-EVIDENCE-STR-SET but) (set! t3-seen? #t))
                      (when (string=? but "WarpGate")
                        (hash-set! seen-enemy-upgs cp (max 1 (hash-ref seen-enemy-upgs cp 0))))
                      (cond
                        [(hash-has-key? TH-STR-SET but)
                         (if (for/or ([p (in-list seen-th-pts)])
                               (<= (dist-xy bx by (car p) (cdr p)) 13.0))
                             (when (eq? en-r 'Zerg)
                               (set! macro-hatch-cnt (fl+ macro-hatch-cnt 1.0)))
                             (set! seen-th-pts (cons (cons bx by) seen-th-pts)))]
                        [(hash-has-key? GAS-STR-SET but)
                         (set! conf-gases (fl+ conf-gases 1.0))
                         (when (fl> lsec rsec)
                           (set! dep-gas-est
                                 (fl+ dep-gas-est (flmin 2250.0 (fl* 2.52 (fl- lsec rsec))))))]
                        [(hash-has-key? PRIMARY-PROD-STR-SET but)
                         (set! seen-prim-prod (fl+ seen-prim-prod 1.0))]
                        [(hash-has-key? TECH-PROD-STR-SET but)
                         (set! seen-tech-prod (fl+ seen-tech-prod 1.0))]))

                    ;; Aggregate causally retained enemy units (`seen-u-ht`) + causal Tech-DAG prerequisites
                    (define retained-army-w 0.0)
                    (define decayed-seen-wk 0.0)
                    (define seen-reaper-cnt 0.0)
                    (define seen-reaper-w 0.0)
                    (define any-combat-unit-seen? #f)
                    (define any-gas-unit-seen? #f)
                    (for ([(utag urec) (in-hash seen-u-ht)])
                      (define uut (vector-ref urec 0))
                      (define uw (vector-ref urec 1))
                      (define uunw (vector-ref urec 2))
                      (define is-wk? (vector-ref urec 3))
                      (define lsec (vector-ref urec 4))
                      (define age (flmax 0.0 (fl- cur-sec lsec)))
                      (when (hash-has-key? T2-EVIDENCE-STR-SET uut) (set! t2-seen? #t))
                      (when (hash-has-key? T3-EVIDENCE-STR-SET uut) (set! t3-seen? #t))
                      (unless is-wk?
                        (set! any-combat-unit-seen? #t)
                        (when (fl> (fl- uw uunw) 1.0)
                          (set! any-gas-unit-seen? #t)))
                      (cond
                        [(> age 360.0) (void)]
                        [is-wk?
                         (set! decayed-seen-wk
                               (fl+ decayed-seen-wk (flexp (fl/ (fl- 0.0 age) 120.0))))]
                        [else
                         (define ret-uw (fl* uw (flexp (fl/ (fl- 0.0 age) 90.0))))
                         (set! retained-army-w (fl+ retained-army-w ret-uw))
                         (when (and (<= age 90.0) (string=? uut "Reaper"))
                           (set! seen-reaper-cnt (fl+ seen-reaper-cnt 1.0))
                           (set! seen-reaper-w (fl+ seen-reaper-w ret-uw)))]))

                    ;; Causal Tech-DAG prerequisites (matching `implied-tech-prereqs` in live OWM)
                    (when (or any-gas-unit-seen? t2-seen? t3-seen? (> seen-tech-prod 0.0))
                      (set! conf-gases (flmax 1.0 conf-gases)))
                    (when (or any-combat-unit-seen? t2-seen? t3-seen? (> seen-tech-prod 0.0))
                      (set! seen-prim-prod (flmax 1.0 seen-prim-prod)))
                    (when (or t2-seen? t3-seen?)
                      (set! seen-tech-prod (flmax 1.0 seen-tech-prod)))

                    (define conf-bases
                      (if scouted-main?
                          (to-fl (length seen-th-pts))
                          (flmax 1.0 (to-fl (length seen-th-pts)))))
                    (define logged (and local (hash-ref (local-view-frames local) cur-gl)))
                    (when (logged-scouting? logged)
                      (set! conf-bases (to-fl (logged-scouting-bases logged)))
                      (set! conf-gases (to-fl (logged-scouting-gases logged))))
                    (define tot-seen-prim (fl+ seen-prim-prod macro-hatch-cnt))

                    ;; Pad summary counts (excluding pads within 16t of our own bases)
                    (define recent-empty-pads 0.0)
                    (define stale-unscouted-pads 0.0)
                    (define nat-cleared-sec -999.0)
                    (define third-cleared-sec -999.0)
                    (for ([pd (in-list pads)])
                      (define px (sim-pad-entry-x pd))
                      (define py (sim-pad-entry-y pd))
                      (define near-our-th?
                        (for/or ([op (in-list our-th-pts)])
                          (<= (dist-xy px py (car op) (cdr op)) 16.0)))
                      (unless near-our-th?
                        (when (sim-pad-entry-is-enemy-nat? pd)
                          (set! nat-cleared-sec (sim-pad-entry-last-cleared-sec pd)))
                        (when (sim-pad-entry-is-enemy-third? pd)
                          (set! third-cleared-sec (sim-pad-entry-last-cleared-sec pd)))
                        (define pst (sim-pad-entry-state pd))
                        (when (and (eq? pst 'confirmed-empty)
                                   (<= (- cur-sec (sim-pad-entry-last-cleared-sec pd)) 75.0))
                          (set! recent-empty-pads (fl+ recent-empty-pads 1.0)))
                        (when (and (not (sim-pad-entry-is-enemy-main? pd))
                                   (not (eq? pst 'confirmed-base))
                                   (or (< (sim-pad-entry-last-seen-sec pd) 0.0)
                                       (>= (- cur-sec (sim-pad-entry-last-seen-sec pd)) 60.0)))
                          (set! stale-unscouted-pads (fl+ stale-unscouted-pads 1.0)))))

                    ;; Causal timing delays & early-aggro score
                    (define-values (nat-opt third-opt) (optimal-nat-and-third-sec en-r our-r))
                    (define wk-k (hash-ref conf-enemy-wk-killed cp 0.0))
                    (define str-k (hash-ref conf-enemy-struct-killed cp 0.0))
                    (define reset-off-sec
                      (flmin 150.0 (/ (+ (* 50.0 wk-k) str-k) 11.0)))
                    (define nat-delay-sec
                      (cond
                        [(hash-ref obs-nat-start-sec cp #f)
                         => (lambda (ns) (flmax 0.0 (- ns (+ nat-opt reset-off-sec))))]
                        [(>= conf-bases 2.0) 0.0]
                        [(>= nat-cleared-sec 0.0)
                         (flmax 0.0 (- nat-cleared-sec (+ nat-opt reset-off-sec)))]
                        [else 0.0]))
                    (define third-delay-sec
                      (cond
                        [(hash-ref obs-third-start-sec cp #f)
                         => (lambda (ts) (flmax 0.0 (- ts (+ third-opt reset-off-sec))))]
                        [(>= conf-bases 3.0) 0.0]
                        [(>= third-cleared-sec 0.0)
                         (flmax 0.0 (- third-cleared-sec (+ third-opt reset-off-sec)))]
                        [else 0.0]))

                    (define one-base-2g?
                      (and (<= conf-bases 1.0) (>= conf-gases 2.0) (>= nat-delay-sec 10.0) (<= cur-sec 270.0)))
                    (define reaper-flood?
                      (or (and (<= cur-sec 360.0) (>= seen-reaper-cnt 2.0))
                          (and (>= seen-reaper-cnt 3.0)
                               (>= seen-reaper-w (fl* 0.35 (flmax 1.0 retained-army-w))))))
                    (define aggro-decay
                      (if (or (<= cur-sec 280.0) reaper-flood?)
                          1.0
                          (flexp (fl/ (fl- 280.0 cur-sec) 120.0))))
                    (define raw-aggro
                      (flmax (hash-ref early-aggro-latch cp 0.0)
                             (flmax (if reaper-flood?
                                        (flclamp (fl+ 0.74 (fl* 0.05 seen-reaper-cnt)) 0.78 0.94)
                                        0.0)
                                    (flmax (if one-base-2g? 0.78 0.0)
                                           (if (and (<= cur-sec 260.0) (>= nat-delay-sec 18.0))
                                               (* 0.72 (fltanh-s (/ nat-delay-sec 35.0)))
                                               0.0)))))
                    (define early-aggro-score (flclamp (* aggro-decay raw-aggro) 0.0 1.0))

                    (define tech-tier
                      (cond [t3-seen? 1.0] [t2-seen? 0.5] [else 0.0]))
                    (define seen-u-cnt (to-fl (hash-ref seen-enemy-upgs cp 0)))
                    (define dt-home (flmax 0.0 (- cur-sec (hash-ref last-home-seen-sec cp 0.0))))
                    (define dt-combat (flmax 0.0 (- cur-sec (hash-ref last-combat-seen-sec cp 0.0))))

                    (define unacc-phys-w
                      (compute-causal-physics-unaccounted
                       #:elapsed-sec cur-sec
                       #:enemy-race en-r
                       #:confirmed-enemy-bases conf-bases
                       #:confirmed-enemy-gases conf-gases
                       #:recent-confirmed-empty-pads recent-empty-pads
                       #:stale-unscouted-pads stale-unscouted-pads
                       #:confirmed-enemy-workers-killed wk-k
                       #:seen-zerg-foundation-bldgs seen-zerg-found
                       #:confirmed-enemy-resources-killed (hash-ref conf-enemy-res-killed cp 0.0)
                       #:confirmed-or-depleted-gas dep-gas-est
                       #:seen-primary-prod tot-seen-prim
                       #:seen-tech-prod seen-tech-prod
                       #:seen-enemy-upgrades seen-u-cnt
                       #:fog-retained-army-val-weighted retained-army-w
                       #:nat-delay-sec nat-delay-sec
                       #:third-delay-sec third-delay-sec
                       #:early-aggro-signal early-aggro-score))

                    (define obs-struct
                      (make-owm-obs-features
                       #:our-race our-r
                       #:enemy-race en-r
                       #:elapsed-sec cur-sec
                       #:our-workers our-workers
                       #:our-bases (max 1 (length our-th-pts))
                       #:our-army-val-weighted our-army-w
                       #:own-total-resources-lost (hash-ref own-res-lost cp 0.0)
                       #:confirmed-enemy-resources-killed (hash-ref conf-enemy-res-killed cp 0.0)
                       #:confirmed-enemy-workers-killed wk-k
                       #:seen-zerg-foundation-bldgs seen-zerg-found
                       #:confirmed-enemy-bases conf-bases
                       #:recent-confirmed-empty-pads recent-empty-pads
                       #:stale-unscouted-pads stale-unscouted-pads
                       #:confirmed-enemy-gases conf-gases
                       #:confirmed-or-depleted-gas dep-gas-est
                       #:decayed-seen-enemy-workers decayed-seen-wk
                       #:seen-primary-prod tot-seen-prim
                       #:seen-tech-prod seen-tech-prod
                       #:seen-tech-tier tech-tier
                       #:seen-enemy-upgrades seen-u-cnt
                       #:visible-enemy-army-val-weighted vis-army-w
                       #:fog-retained-army-val-weighted retained-army-w
                       #:dt-since-enemy-main-or-nat-seen dt-home
                       #:dt-since-enemy-combat-seen dt-combat
                       #:nat-delay-sec nat-delay-sec
                       #:third-delay-sec third-delay-sec
                       #:physics-unaccounted-weighted unacc-phys-w
                       #:early-aggro-signal early-aggro-score))

                    ;; True enemy clade simplex
                    (define clade-sum
                      (for/fold ([s 0.0]) ([k (in-range 5)])
                        (fl+ s (flvector-ref true-clade-vals k))))
                    (define true-clade-shares (make-flvector 5 0.0))
                    (if (fl> clade-sum 0.0)
                        (for ([k (in-range 5)])
                          (flvector-set! true-clade-shares k
                                         (fl/ (flvector-ref true-clade-vals k) clade-sum)))
                        (begin
                          (flvector-set! true-clade-shares 0 0.50)
                          (flvector-set! true-clade-shares 1 0.30)
                          (flvector-set! true-clade-shares 2 0.12)
                          (flvector-set! true-clade-shares 3 0.07)
                          (flvector-set! true-clade-shares 4 0.01)))

                    (define qst (hash-ref latest-stats qp #f))
                    (define ip-army-w
                      (if (hash? qst)
                          (fl+ (to-fl (hash-ref qst 5 0))
                               (fl* 1.5 (to-fl (hash-ref qst 8 0))))
                          0.0))
                    (define enemy-floating-bank-w
                      (if (hash? qst)
                          (fl+ (to-fl (hash-ref qst 0 0))
                               (fl* 1.5 (to-fl (hash-ref qst 1 0))))
                          0.0))
                    ;; Training sample weight: GM Pro priority (`3.85`) and smooth down-weighting
                    ;; of bank-hoarding (`floating > 850`) or passive unharassed low-conversion
                    ;; ladder scripts, while keeping x-vec 100% causal and held-out val unweighted.
                    (define bank-wt
                      (flmax 0.14
                             (flexp (fl/ (fl- 0.0 (flmax 0.0 (fl- enemy-floating-bank-w 850.0)))
                                         850.0))))
                    (define passive-script-mult
                      (if (and (fl>= cur-sec 300.0)
                               (fl< wk-k 5.0)
                               (fl< str-k 350.0)
                               (fl< (fl+ true-en-army-w ip-army-w) (fl* 0.30 unacc-phys-w)))
                          0.65
                          1.0))
                    (define stalled-econ-mult
                      (if (and (fl>= cur-sec 240.0)
                               (fl< wk-k 5.0)
                               (fl< str-k 350.0)
                               (>= (length true-en-th-pts) 2)
                               (or (fl< true-en-workers 26.0)
                                   (and (fl>= cur-sec 300.0) (fl<= true-en-gases 1.0))))
                          0.30
                          1.0))
                    (define train-wt
                      (if (eq? cohort-sym 'pro-corpus)
                          3.25
                          (flmax 0.12 (fl* bank-wt (fl* passive-script-mult stalled-econ-mult)))))

                    (define sample
                      (owm-replay-sample
                       game-id
                       cohort-sym
                       our-r
                       en-r
                       cur-sec
                       cur-gl
                       (owm-obs-features->flvector obs-struct)
                       vis-army-w
                       vis-army-unw
                       conf-bases
                       conf-gases
                       (fl+ tot-seen-prim seen-tech-prod)
                       scouted-main?
                       seen-u-cnt
                       retained-army-w
                       dt-combat
                       unacc-phys-w
                       (flclamp true-en-workers 0.0 90.0)
                       (flclamp (to-fl (length true-en-th-pts)) 0.0 8.0)
                       (flclamp true-en-gases 0.0 12.0)
                       true-en-army-w
                       (fl+ true-en-army-w ip-army-w)
                       true-en-army-unw
                       (flclamp (to-fl (hash-ref true-upgs qp 0)) 0.0 OWM-MAX-PRED-UPGRADES)
                       true-clade-shares
                       train-wt))
                    ;; Preserve tracker targets and weights, but use the actual
                    ;; input and all decoder bounds when the bot recorded them.
                    (if (owm-training-frame? logged)
                        (struct-copy owm-replay-sample sample
                          [x-vec (owm-training-frame-x logged)]
                          [vis-army-w (owm-training-frame-visible logged)]
                          [vis-army-unw (owm-training-frame-unweighted logged)]
                          [conf-bases (owm-training-frame-bases logged)]
                          [conf-gases (owm-training-frame-gases logged)]
                          [seen-prod (owm-training-frame-production logged)]
                          [scouted-main? (owm-training-frame-scouted? logged)]
                          [seen-upgs (owm-training-frame-upgrades logged)]
                          [retained-army-w (owm-training-frame-retained logged)]
                          [dt-combat-sec (owm-training-frame-contact-age logged)])
                        sample))

                  ;; Step through tracker stream
                  (for ([ev (in-list evs)])
                    (define gl (car ev))
                    (define sec (/ (to-fl gl) 22.4))
                    (define eid (cadr ev))
                    (define pl (caddr ev))

                    ;; Flush any pending exact audit frames reached before `gl`
                    (let aloop ()
                      (when (and (pair? pending-audit-frames)
                                 (> gl (car pending-audit-frames)))
                        (define af (car pending-audit-frames))
                        (set! pending-audit-frames (cdr pending-audit-frames))
                        (set! audit-results
                              (cons (capture-snapshot-for-pid target-audit-pid af (/ (to-fl af) 22.4))
                                    audit-results))
                        (aloop)))

                    (when (hash? pl)
                      (case eid
                        [(1 6)
                         (define tidx (hash-ref pl 0 0))
                         (define trec (hash-ref pl 1 0))
                         (define tag (bitwise-ior (arithmetic-shift tidx 18) trec))
                         (define cp (hash-ref pl 3 0))
                         (define ut (b->s (hash-ref pl 2 #"")))
                         (define ux (to-fl (hash-ref pl 5 0)))
                         (define uy (to-fl (hash-ref pl 6 0)))
                         (hash-set! idx->tag tidx tag)
                         (when (and (memv cp active-pids) (not (dummy-or-neutral-utype? ut)))
                           (define is-sth? (equal? (hash-ref start-th-tag cp #f) tag))
                           (hash-set! live-units tag
                                      (sim-live-unit cp ut (= eid 1) gl
                                                     (if (= eid 1) sec (+ sec 30.0))
                                                     ux uy is-sth?)))]
                        [(7)
                         (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                  (hash-ref pl 1 0)))
                         (define lu (hash-ref live-units tag #f))
                         (when lu
                           (set-sim-live-unit-ready?! lu #t)
                           (set-sim-live-unit-done-sec! lu sec))]
                        [(3)
                         (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                  (hash-ref pl 1 0)))
                         (define lu (hash-ref live-units tag #f))
                         (when lu (set-sim-live-unit-pid! lu (hash-ref pl 2 0)))]
                        [(4)
                         (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                  (hash-ref pl 1 0)))
                         (define ut (b->s (hash-ref pl 2 #"")))
                         (define lu (hash-ref live-units tag #f))
                         (when (and lu (not (string=? ut "")))
                           (set-sim-live-unit-utype! lu ut))]
                        [(5)
                         (define cp (hash-ref pl 0 0))
                         (define upg (b->s (hash-ref pl 1 #"")))
                         (when (and (memv cp active-pids) (combat-upgrade-event-str? upg))
                           (hash-update! true-upgs cp add1 0))]
                        [(8)
                         (define first-idx (hash-ref pl 0 0))
                         (define items (hash-ref pl 1 '()))
                         (define moved-tags '())
                         (let ploop ([cur-idx first-idx] [rem items])
                           (when (and (pair? rem) (pair? (cdr rem)) (pair? (cddr rem)))
                             (define next-idx (+ cur-idx (car rem)))
                             (define px (to-fl (cadr rem)))
                             (define py (to-fl (caddr rem)))
                             (define tag (hash-ref idx->tag next-idx #f))
                             (define lu (and tag (hash-ref live-units tag #f)))
                             (when lu
                               (set-sim-live-unit-x! lu px)
                               (set-sim-live-unit-y! lu py)
                               (set! moved-tags (cons (cons tag lu) moved-tags)))
                             (ploop next-idx (cdddr rem))))
                         ;; Causal transient-vision update when units move on SUnitPositionsEvent
                         (when (pair? moved-tags)
                           (for ([vw (in-list active-pids)])
                             (define av-pts (get-ally-vision-pts vw))
                             (define qp (other-pid vw))
                             (define seen-u-ht (hash-ref seen-units-by-pid vw))
                             (define seen-b-ht (hash-ref seen-bldgs-by-pid vw))
                             (for ([pr (in-list moved-tags)])
                               (define mtag (car pr))
                               (define mlu (cdr pr))
                               (when (= (sim-live-unit-pid mlu) qp)
                                 (define mux (sim-live-unit-x mlu))
                                 (define muy (sim-live-unit-y mlu))
                                 (when (pt-in-vision? av-pts mux muy)
                                   (define mut (sim-live-unit-utype mlu))
                                   (cond
                                     [(hash-has-key? ALL-STRUCTURE-STR-SET mut)
                                      (define isec (/ (to-fl (sim-live-unit-init-gl mlu)) 22.4))
                                      (define rsec (sim-live-unit-done-sec mlu))
                                      (hash-set! seen-b-ht mtag
                                                 (vector mut mux muy isec rsec (sim-live-unit-is-start-th? mlu) sec))]
                                     [else
                                      (define spec (lookup-tracker-unit-spec mut))
                                      (define is-wk? (hash-has-key? WORKER-STR-SET mut))
                                      (define is-cmb? (vector-ref spec 0))
                                      (when (or is-wk? is-cmb?)
                                        (hash-set! seen-u-ht mtag
                                                   (vector mut (vector-ref spec 3) (vector-ref spec 4) is-wk? sec)))
                                      (when is-cmb?
                                        (hash-set! last-combat-seen-sec vw sec))]))))))]
                        [(2)
                         (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                  (hash-ref pl 1 0)))
                         (define lu (hash-ref live-units tag #f))
                         (define kpid (hash-ref pl 2 #f))
                         (define dx (to-fl (hash-ref pl 3 0)))
                         (define dy (to-fl (hash-ref pl 4 0)))
                         (define k-idx (hash-ref pl 5 #f))
                         (define k-rec (hash-ref pl 6 #f))
                         (define ktag
                           (and (exact-integer? k-idx)
                                (exact-integer? k-rec)
                                (bitwise-ior (arithmetic-shift k-idx 18) k-rec)))
                         (when lu
                           (define dead-cp (sim-live-unit-pid lu))
                           (define dead-ut (sim-live-unit-utype lu))
                           (when (memv dead-cp active-pids)
                             (define opp-cp (other-pid dead-cp))
                             ;; When `opp-cp`'s unit kills `dead-cp`'s unit, `dead-cp` causally sees `ktag`
                             (when (and ktag (equal? kpid opp-cp))
                               (define klu (hash-ref live-units ktag #f))
                               (when klu
                                 (define kut (sim-live-unit-utype klu))
                                 (define kspec (lookup-tracker-unit-spec kut))
                                 (when (vector-ref kspec 0)
                                   (hash-set! (hash-ref seen-units-by-pid dead-cp) ktag
                                              (vector kut (vector-ref kspec 3) (vector-ref kspec 4) #f sec))
                                   (hash-set! last-combat-seen-sec dead-cp sec))))
                             (define is-drone? (or (string=? dead-ut "Drone") (string=? dead-ut "DroneBurrowed")))
                             (define is-templar? (or (string=? dead-ut "HighTemplar") (string=? dead-ut "DarkTemplar")))
                             (define morph-death?
                               (cond
                                 [is-drone?
                                  (or (not kpid)
                                      (= kpid dead-cp)
                                      (consume-zerg-bldg-morph! dead-cp gl dx dy))]
                                 [is-templar?
                                  (or (not kpid)
                                      (= kpid dead-cp)
                                      (consume-archon-morph! dead-cp gl dx dy))]
                                 [else #f]))
                             (define self-cancel?
                               (and (or (hash-has-key? ALL-STRUCTURE-STR-SET dead-ut)
                                        (hash-has-key? COMBAT-COCOON-STR-SET dead-ut))
                                    (or (not kpid) (= kpid dead-cp))))
                             (define av-opp (get-ally-vision-pts opp-cp))
                             (define seen-death?
                               (or (equal? kpid opp-cp)
                                   (pt-in-vision? av-opp dx dy)))

                             ;; Remove from causal memory only when seen or credited to `opp-cp`
                             (when seen-death?
                               (hash-remove! (hash-ref seen-units-by-pid opp-cp) tag)
                               (hash-remove! (hash-ref seen-bldgs-by-pid opp-cp) tag))

                             (unless (or morph-death?
                                         self-cancel?
                                         (and (hash-has-key? EXCLUDED-FROM-ARMY-STR-SET dead-ut)
                                              (not (hash-has-key? WORKER-STR-SET dead-ut))
                                              (not (string=? dead-ut "Overlord"))
                                              (not (string=? dead-ut "Overseer"))
                                              (not (string=? dead-ut "Observer"))))
                               (define is-wk? (hash-has-key? WORKER-STR-SET dead-ut))
                               (define is-str? (hash-has-key? ALL-STRUCTURE-STR-SET dead-ut))
                               (define sym (tracker-str->canon-sym dead-ut))
                               (define cpair (or (sc2-unit-total-cost-pair-opt sym) (cons 0 0)))
                               (define tot-w-cost (fl+ (to-fl (car cpair)) (fl* 1.5 (to-fl (cdr cpair)))))
                               (when (fl> tot-w-cost 0.0)
                                 (hash-update! own-res-lost dead-cp (lambda (s) (fl+ s tot-w-cost)) 0.0)
                                 (when seen-death?
                                   (hash-update! conf-enemy-res-killed opp-cp (lambda (s) (fl+ s tot-w-cost)) 0.0)
                                   (when is-wk?
                                     (hash-update! conf-enemy-wk-killed opp-cp (lambda (s) (fl+ s 1.0)) 0.0))
                                   (when is-str?
                                     (hash-update! conf-enemy-struct-killed opp-cp (lambda (s) (fl+ s tot-w-cost)) 0.0))
                                   (hash-set! last-combat-seen-sec opp-cp sec)))))
                           (hash-remove! live-units tag))]
                        [(0)
                         (define cp (hash-ref pl 0 0))
                         (define st (hash-ref pl 1 #f))
                         (when (and (memv cp active-pids) (hash? st))
                           (hash-set! latest-stats cp st)
                           (cond
                             [(and (not audit-frames)
                                   (>= sec 35.0)
                                   (<= sec (- dur-sec 12.0))
                                   (>= (- sec (hash-ref last-sample-sec cp)) sample-step-sec))
                              (hash-set! last-sample-sec cp sec)
                              (set! samples-out
                                    (cons (capture-snapshot-for-pid cp gl sec) samples-out))]
                             [(and audit-frames (not local)
                                   target-audit-pid
                                   (= cp target-audit-pid)
                                   (>= sec 35.0)
                                   (>= (- sec (hash-ref last-sample-sec cp)) sample-step-sec))
                              (hash-set! last-sample-sec cp sec)
                              (void (capture-snapshot-for-pid cp gl sec))]))])))

                  (if audit-frames
                      (reverse audit-results)
                      (reverse samples-out))))))))

(define (parse-replay-owm-samples rep-path game-id cohort-sym)
  (simulate-replay-causal-owm rep-path game-id cohort-sym #:sample-step-sec 14.0))

(define (audit-replay-checkpoints rep-path game-id bot-substr frames)
  (simulate-replay-causal-owm rep-path game-id 'ladder-arena
                              #:audit-frames frames
                              #:audit-bot-substr bot-substr))

;; -----------------------------------------------------------------------------
;; 5. Legacy Envelope Baseline (for Held-Out Comparison)
;; -----------------------------------------------------------------------------

;; Reproduces the legacy hand-coded standing-army envelope + post-90s combat-silence
;; decay (`lib/opponent-world-model.rkt` lines 2876-3086) for fair apples-to-apples
;; evaluation against `owm-state-net`.
(define (evaluate-legacy-envelope-baseline smp)
  (define sec (owm-replay-sample-sec smp))
  (define er (owm-replay-sample-enemy-race smp))
  (define conf-b (owm-replay-sample-conf-bases smp))
  (define conf-g (owm-replay-sample-conf-gases smp))
  (define vis-w (owm-replay-sample-vis-army-w smp))
  (define vis-unw (owm-replay-sample-vis-army-unw smp))
  (define ret-w (owm-replay-sample-retained-army-w smp))
  (define dt-cmb (owm-replay-sample-dt-combat-sec smp))
  (define seen-u (owm-replay-sample-seen-upgs smp))
  (define xv (owm-replay-sample-x-vec smp))
  (define wk-killed (* 30.0 (flvector-ref xv 12)))
  (define scouted-main? (owm-replay-sample-scouted-main? smp))
  (define seen-prod (owm-replay-sample-seen-prod smp))

  (define happy-b
    (cond [(>= sec 540.0) 4.0]
          [(>= sec 310.0) 3.0]
          [(>= sec 125.0) 2.0]
          [else 1.0]))
  (define est-b (flmax conf-b (flmin 3.0 happy-b)))
  (define est-g (flmax conf-g (flmin 6.0 (* 1.5 est-b))))
  (define est-w
    (flclamp (- (+ 12.0 (* 0.125 sec (flmin 2.2 est-b))) wk-killed) 8.0 66.0))

  ;; Legacy standing-army mineral + gas envelope with 90s combat-silence decay
  (define min-env
    (cond
      [(<= est-b 1.0) (flmin 1350.0 (* 7.2 (flmax 0.0 (- sec 65.0))))]
      [(<= est-b 2.0) (flmin 1500.0 (* 5.0 (flmax 0.0 (- sec 90.0))))]
      [else (flmin 2950.0 (+ (flmin 1400.0 (* 5.0 (flmax 0.0 (- sec 90.0))))
                             (* 2.6 (flmax 0.0 (- sec 220.0)))))]))
  (define gas-env
    (cond
      [(<= est-b 1.0) (flmin 500.0 (* 2.6 (flmax 0.0 (- sec 85.0))))]
      [(<= est-b 2.0) (flmin 780.0 (* 2.9 (flmax 0.0 (- sec 110.0))))]
      [else (flmin 1330.0 (* 4.8 (flmax 0.0 (- sec 140.0))))]))
  (define raw-unseen
    (* 0.65 (+ (* 0.87 (flmax 0.0 (- min-env (* 0.65 ret-w))))
               (* 1.50 (flmax 0.0 (- gas-env (* 0.25 ret-w)))))))
  (define silence-mult
    (if (> dt-cmb 90.0)
        (flmax 0.10 (expt 0.5 (/ (- dt-cmb 90.0) 45.0)))
        1.0))
  (define wiped-mult
    (if (and scouted-main? (<= conf-b 0.0) (<= seen-prod 0.0)) 0.12 1.0))
  (define p50
    (flmax vis-w (+ ret-w (* wiped-mult silence-mult raw-unseen))))
  (define p80 (* 1.32 p50))
  (define unw-p50 (flmax vis-unw (flround (* 0.82 p50))))
  (define est-u
    (flmax seen-u (if (>= sec 420.0) 1.5 (if (>= sec 270.0) 0.5 0.0))))
  (define clades
    (case er
      [(Zerg)    (hasheq 'bio-light 0.50 'armored-mech-robo 0.30 'splash-siege 0.12 'flyer-harass 0.07 'capital-air 0.01)]
      [(Protoss) (hasheq 'bio-light 0.32 'armored-mech-robo 0.42 'splash-siege 0.16 'flyer-harass 0.08 'capital-air 0.02)]
      [else      (hasheq 'bio-light 0.52 'armored-mech-robo 0.22 'splash-siege 0.14 'flyer-harass 0.10 'capital-air 0.02)]))
  (owm-state-prediction est-w est-b est-g p50 p80 unw-p50 est-u clades))

;; -----------------------------------------------------------------------------
;; 6. Training Loop (`32 -> 48 -> 32 -> 12` GELU MLP + Linear Skip)
;; -----------------------------------------------------------------------------

(define (huber-grad pred target delta)
  (define err (fl- pred target))
  (cond
    [(fl> err delta) 1.0]
    [(fl< err (fl- 0.0 delta)) -1.0]
    [else (fl/ err delta)]))

;; Smooth pinball quantile gradient d/d(pred) rho_tau(target - pred)
;; Stationary where P(target <= pred) = tau.
(define (smooth-pinball-grad pred target tau eps)
  (define diff (fl- pred target))
  (cond
    [(fl< diff (fl- 0.0 eps)) (fl- 0.0 tau)]
    [(fl> diff eps) (fl- 1.0 tau)]
    [else
     (fl+ (fl- 0.0 tau)
          (fl* 0.5 (fl/ (fl+ diff eps) eps)))]))

(define (adam-step! param grad m v step lr l2 [anchor #f])
  (define b1c (- 1.0 (expt 0.9 step)))
  (define b2c (- 1.0 (expt 0.999 step)))
  (define n (flvector-length param))
  (for ([i (in-range n)])
    (define p (flvector-ref param i))
    (define p0 (if anchor (flvector-ref anchor i) 0.0))
    (define g (fl+ (flvector-ref grad i) (fl* l2 (fl- p p0))))
    (define mi (fl+ (fl* 0.9 (flvector-ref m i)) (fl* 0.1 g)))
    (define vi (fl+ (fl* 0.999 (flvector-ref v i)) (fl* 0.001 (fl* g g))))
    (flvector-set! m i mi)
    (flvector-set! v i vi)
    (define mh (fl/ mi b1c))
    (define vh (fl/ vi b2c))
    (flvector-set! param i (fl- p (fl* lr (fl/ mh (fl+ (flsqrt vh) 1e-8)))))))

(define (init-prior-skip-and-bias)
  (define ws (make-flvector (* OWM-STATE-OUT-DIM OWM-OBS-FEATURE-DIM) 0.0))
  (define bo (make-flvector OWM-STATE-OUT-DIM 0.0))
  (define (set-skip! head feat val)
    (flvector-set! ws (+ (* head OWM-OBS-FEATURE-DIM) feat) val))

  ;; Head 0: workers (sigmoid * 90)
  (flvector-set! bo 0 -0.65)
  (set-skip! 0 6  2.40)   ;; elapsed-min-norm (+)
  (set-skip! 0 12 -1.35)  ;; enemy-wk-killed-norm (-)
  (set-skip! 0 14 1.10)   ;; confirmed-bases-norm (+)
  (set-skip! 0 19 0.85)   ;; seen-workers-norm (+)
  (set-skip! 0 31 -0.80)  ;; early-aggro-signal (-)

  ;; Head 1: bases (sigmoid * 8)
  (flvector-set! bo 1 -1.35)
  (set-skip! 1 6  2.20)
  (set-skip! 1 14 1.80)
  (set-skip! 1 15 -0.75)
  (set-skip! 1 16 0.45)
  (set-skip! 1 31 -0.95)

  ;; Head 2: gases (sigmoid * 12)
  (flvector-set! bo 2 -1.45)
  (set-skip! 2 6  2.40)
  (set-skip! 2 14 1.20)
  (set-skip! 2 17 1.85)
  (set-skip! 2 18 0.85)

  ;; Head 3: z_unseen_50 (softplus -> log1p unseen army)
  (flvector-set! bo 3 5.20)
  (set-skip! 3 6  3.10)   ;; elapsed time (+)
  (set-skip! 3 11 -1.10)  ;; enemy-killed-norm (-)
  (set-skip! 3 12 -0.85)  ;; enemy-wk-killed-norm (-)
  (set-skip! 3 14 0.80)   ;; confirmed-bases (+)
  (set-skip! 3 16 0.55)   ;; unscouted-pads (+)
  (set-skip! 3 20 0.65)   ;; seen-primary-prod (+)
  (set-skip! 3 21 0.65)   ;; seen-tech-prod (+)
  (set-skip! 3 24 -1.20)  ;; visible-army-val-norm (reduces unseen portion when already in sight)
  (set-skip! 3 25 0.90)   ;; retained-army-val-norm (+)
  (set-skip! 3 30 2.20)   ;; physics-unaccounted-norm (+)

  ;; Head 4: z_spread_80 (softplus -> log1p(p80 - p50))
  (flvector-set! bo 4 4.80)
  (set-skip! 4 6  1.80)
  (set-skip! 4 16 0.70)
  (set-skip! 4 26 0.55)
  (set-skip! 4 27 0.55)
  (set-skip! 4 30 1.25)

  ;; Head 5: unweighted ratio
  (flvector-set! bo 5 0.15)
  (set-skip! 5 18 -0.60)
  (set-skip! 5 22 -0.45)

  ;; Head 6: upgrades (sigmoid * 9)
  (flvector-set! bo 6 -2.60)
  (set-skip! 6 6  2.80)
  (set-skip! 6 22 0.95)
  (set-skip! 6 23 2.40)

  ;; Heads 7..11: clades
  (flvector-set! bo 7  0.80)
  (flvector-set! bo 8  0.40)
  (flvector-set! bo 9 -0.20)
  (flvector-set! bo 10 -0.50)
  (flvector-set! bo 11 -1.80)
  (set-skip! 7 4  0.55)   ;; Terran -> bio-light
  (set-skip! 8 5  0.55)   ;; Protoss -> armored-mech-robo
  (set-skip! 9 22 0.65)   ;; tech-tier -> splash-siege
  (set-skip! 10 21 0.45)  ;; tech-prod -> flyer-harass
  (set-skip! 11 22 1.10)  ;; T3 -> capital-air
  (values ws bo))

(define (evaluate-sample-with-weights smp wts)
  (define z
    (evaluate-owm-state-raw-logits-with-weights
     (owm-replay-sample-x-vec smp)
     (owm-net-weights-w-skip wts)
     (owm-net-weights-b-out wts)
     (owm-net-weights-w1 wts)
     (owm-net-weights-b1 wts)
     (owm-net-weights-w2 wts)
     (owm-net-weights-b2 wts)
     (owm-net-weights-w3 wts)))
  (decode-owm-state-logits
   z
   #:visible-army-val-weighted (owm-replay-sample-vis-army-w smp)
   #:visible-army-val-unweighted (owm-replay-sample-vis-army-unw smp)
   #:confirmed-bases (owm-replay-sample-conf-bases smp)
   #:confirmed-gases (owm-replay-sample-conf-gases smp)
   #:seen-prod-count (owm-replay-sample-seen-prod smp)
   #:scouted-enemy-main? (owm-replay-sample-scouted-main? smp)
   #:seen-upgrades (owm-replay-sample-seen-upgs smp)))

(define (clone-owm-flvec v)
  (for/flvector #:length (flvector-length v) ([i (in-range (flvector-length v))])
    (flvector-ref v i)))

(define (train-owm-state-weights
         train-samples
         #:epochs [epochs 42]
         #:batch-size [batch-size 128]
         #:lr [base-lr 0.0028]
         #:l2 [l2-decay 0.0004]
         #:init-weights [init-wts #f]
         #:output-heads [heads #f]
         #:seed [seed 20263101])
  ;; With output-only fine tuning, shared layers, all other output rows and
  ;; post-training quantile calibration stay frozen at the supplied weights.
  (when heads
    (unless (and init-wts (list? heads) (pair? heads)
                 (andmap (lambda (i) (and (exact-nonnegative-integer? i)
                                          (< i OWM-STATE-OUT-DIM))) heads))
      (error 'train-owm-state-weights "Output-only tuning requires initial weights and valid heads")))
  (define prng (make-pseudo-random-generator))
  (parameterize ([current-pseudo-random-generator prng])
    (random-seed seed)
    (define (rand-flvec n scale)
      (define v (make-flvector n 0.0))
      (for ([i (in-range n)])
        (flvector-set! v i (* scale (- (* 2.0 (random)) 1.0))))
      v)

    (define-values (w-skip0 b-out0) (init-prior-skip-and-bias))
    (define w-skip (if init-wts (clone-owm-flvec (owm-net-weights-w-skip init-wts)) w-skip0))
    (define b-out  (if init-wts (clone-owm-flvec (owm-net-weights-b-out init-wts)) b-out0))
    (define w1 (if init-wts
                   (clone-owm-flvec (owm-net-weights-w1 init-wts))
                   (rand-flvec (* OWM-STATE-H1-DIM OWM-OBS-FEATURE-DIM) 0.08)))
    (define b1 (if init-wts
                   (clone-owm-flvec (owm-net-weights-b1 init-wts))
                   (make-flvector OWM-STATE-H1-DIM 0.0)))
    (define w2 (if init-wts
                   (clone-owm-flvec (owm-net-weights-w2 init-wts))
                   (rand-flvec (* OWM-STATE-H2-DIM OWM-STATE-H1-DIM) 0.07)))
    (define b2 (if init-wts
                   (clone-owm-flvec (owm-net-weights-b2 init-wts))
                   (make-flvector OWM-STATE-H2-DIM 0.0)))
    (define w3 (if init-wts
                   (clone-owm-flvec (owm-net-weights-w3 init-wts))
                   (rand-flvec (* OWM-STATE-OUT-DIM OWM-STATE-H2-DIM) 0.04)))
    (define all-anchors
      (if init-wts
          (list (owm-net-weights-w-skip init-wts)
                (owm-net-weights-b-out init-wts)
                (owm-net-weights-w1 init-wts)
                (owm-net-weights-b1 init-wts)
                (owm-net-weights-w2 init-wts)
                (owm-net-weights-b2 init-wts)
                (owm-net-weights-w3 init-wts))
          '(#f #f #f #f #f #f #f)))

    (define all-p (list w-skip b-out w1 b1 w2 b2 w3))
    (define all-g (map (lambda (p) (make-flvector (flvector-length p) 0.0)) all-p))
    (define all-m (map (lambda (p) (make-flvector (flvector-length p) 0.0)) all-p))
    (define all-v (map (lambda (p) (make-flvector (flvector-length p) 0.0)) all-p))
    (match-define (list g-ws g-bo g-w1 g-b1 g-w2 g-b2 g-w3) all-g)

    (define u1-buf (make-flvector OWM-STATE-H1-DIM 0.0))
    (define h1-buf (make-flvector OWM-STATE-H1-DIM 0.0))
    (define u2-buf (make-flvector OWM-STATE-H2-DIM 0.0))
    (define h2-buf (make-flvector OWM-STATE-H2-DIM 0.0))
    (define z-buf  (make-flvector OWM-STATE-OUT-DIM 0.0))
    (define dz-buf (make-flvector OWM-STATE-OUT-DIM 0.0))
    (define dh2-buf (make-flvector OWM-STATE-H2-DIM 0.0))

    (define (fwd-into-bufs! x)
      (for ([i (in-range OWM-STATE-H1-DIM)])
        (define row (fx* i OWM-OBS-FEATURE-DIM))
        (define s
          (for/fold ([acc (flvector-ref b1 i)]) ([j (in-range OWM-OBS-FEATURE-DIM)])
            (fl+ acc (fl* (flvector-ref w1 (fx+ row j)) (flvector-ref x j)))))
        (flvector-set! u1-buf i s)
        (flvector-set! h1-buf i (flgelu-s s)))
      (for ([i (in-range OWM-STATE-H2-DIM)])
        (define row (fx* i OWM-STATE-H1-DIM))
        (define s
          (for/fold ([acc (flvector-ref b2 i)]) ([j (in-range OWM-STATE-H1-DIM)])
            (fl+ acc (fl* (flvector-ref w2 (fx+ row j)) (flvector-ref h1-buf j)))))
        (flvector-set! u2-buf i s)
        (flvector-set! h2-buf i (flgelu-s s)))
      (for ([k (in-range OWM-STATE-OUT-DIM)])
        (define srow (fx* k OWM-OBS-FEATURE-DIM))
        (define rrow (fx* k OWM-STATE-H2-DIM))
        (define sz
          (for/fold ([acc (flvector-ref b-out k)]) ([j (in-range OWM-OBS-FEATURE-DIM)])
            (fl+ acc (fl* (flvector-ref w-skip (fx+ srow j)) (flvector-ref x j)))))
        (define rz
          (for/fold ([acc sz]) ([j (in-range OWM-STATE-H2-DIM)])
            (fl+ acc (fl* (flvector-ref w3 (fx+ rrow j)) (flvector-ref h2-buf j)))))
        (flvector-set! z-buf k rz)))

    (define (bwd-from-dz! x)
      (for ([j (in-range OWM-STATE-H2-DIM)])
        (flvector-set! dh2-buf j 0.0))
      (for ([k (in-range OWM-STATE-OUT-DIM)]
            #:when (or (not heads) (memv k heads)))
        (define dzk (flvector-ref dz-buf k))
        (when (fl> (flabs dzk) 1e-15)
          (flvector-set! g-bo k (fl+ (flvector-ref g-bo k) dzk))
          (define srow (fx* k OWM-OBS-FEATURE-DIM))
          (for ([j (in-range OWM-OBS-FEATURE-DIM)])
            (define idx (fx+ srow j))
            (flvector-set! g-ws idx (fl+ (flvector-ref g-ws idx) (fl* dzk (flvector-ref x j)))))
          (define rrow (fx* k OWM-STATE-H2-DIM))
          (for ([j (in-range OWM-STATE-H2-DIM)])
            (define idx (fx+ rrow j))
            (flvector-set! g-w3 idx (fl+ (flvector-ref g-w3 idx) (fl* dzk (flvector-ref h2-buf j))))
            (flvector-set! dh2-buf j (fl+ (flvector-ref dh2-buf j)
                                          (fl* dzk (flvector-ref w3 idx)))))))
      (for ([i (in-range OWM-STATE-H2-DIM)])
        (define du2 (fl* (flvector-ref dh2-buf i) (flgelu-grad-s (flvector-ref u2-buf i))))
        (when (fl> (flabs du2) 1e-15)
          (flvector-set! g-b2 i (fl+ (flvector-ref g-b2 i) du2))
          (define row (fx* i OWM-STATE-H1-DIM))
          (for ([j (in-range OWM-STATE-H1-DIM)])
            (define idx (fx+ row j))
            (flvector-set! g-w2 idx (fl+ (flvector-ref g-w2 idx) (fl* du2 (flvector-ref h1-buf j)))))))
      (for ([j (in-range OWM-STATE-H1-DIM)])
        (define dh1
          (for/fold ([acc 0.0]) ([i (in-range OWM-STATE-H2-DIM)])
            (define du2 (fl* (flvector-ref dh2-buf i) (flgelu-grad-s (flvector-ref u2-buf i))))
            (fl+ acc (fl* du2 (flvector-ref w2 (fx+ (fx* i OWM-STATE-H1-DIM) j))))))
        (define du1 (fl* dh1 (flgelu-grad-s (flvector-ref u1-buf j))))
        (when (fl> (flabs du1) 1e-15)
          (flvector-set! g-b1 j (fl+ (flvector-ref g-b1 j) du1))
          (define row (fx* j OWM-OBS-FEATURE-DIM))
          (for ([m (in-range OWM-OBS-FEATURE-DIM)])
            (define idx (fx+ row m))
            (flvector-set! g-w1 idx (fl+ (flvector-ref g-w1 idx) (fl* du1 (flvector-ref x m))))))))

    ;; Build physical monotonicity pairs across all 9 matchups:
    ;;   (A) Elapsed undisturbed fog growth: 120s < 300s < 480s -> workers, bases, army_p50 increase
    ;;   (B) Heavy confirmed enemy attrition dealt at 360s: 0 kills vs 18 wk + 2400 res killed -> workers & army_p50 decrease
    (define mono-pairs
      (let ([pairs '()])
        (for* ([our-r (in-list '(Zerg Terran Protoss))]
               [en-r  (in-list '(Zerg Terran Protoss))])
          (define f-90
            (owm-obs-features->flvector
             (make-owm-obs-features #:our-race our-r #:enemy-race en-r
                                    #:elapsed-sec 90.0 #:our-workers 19 #:our-bases 2
                                    #:our-army-val-weighted 150.0 #:confirmed-enemy-bases 1
                                    #:stale-unscouted-pads 4 #:dt-since-enemy-main-or-nat-seen 60.0
                                    #:dt-since-enemy-combat-seen 60.0)))
          (define f-240
            (owm-obs-features->flvector
             (make-owm-obs-features #:our-race our-r #:enemy-race en-r
                                    #:elapsed-sec 240.0 #:our-workers 42 #:our-bases 3
                                    #:our-army-val-weighted 1200.0 #:confirmed-enemy-bases 1
                                    #:stale-unscouted-pads 4 #:dt-since-enemy-main-or-nat-seen 120.0
                                    #:dt-since-enemy-combat-seen 100.0)))
          (define f-480
            (owm-obs-features->flvector
             (make-owm-obs-features #:our-race our-r #:enemy-race en-r
                                    #:elapsed-sec 480.0 #:our-workers 68 #:our-bases 4
                                    #:our-army-val-weighted 3800.0 #:confirmed-enemy-bases 1
                                    #:stale-unscouted-pads 4 #:dt-since-enemy-main-or-nat-seen 180.0
                                    #:dt-since-enemy-combat-seen 140.0)))
          (define f-prod-fog
            (owm-obs-features->flvector
             (make-owm-obs-features #:our-race our-r #:enemy-race en-r
                                    #:elapsed-sec 440.0 #:our-workers 58 #:our-bases 4
                                    #:our-army-val-weighted 2200.0 #:confirmed-enemy-bases 2
                                    #:confirmed-enemy-gases 4 #:seen-primary-prod 4 #:seen-tech-prod 0
                                    #:seen-tech-tier 0.0 #:seen-enemy-upgrades 1 #:stale-unscouted-pads 2
                                    #:dt-since-enemy-main-or-nat-seen 0.0
                                    #:dt-since-enemy-combat-seen 440.0)))
          (set! pairs (cons (vector 'time-growth f-240 f-90) pairs))
          (set! pairs (cons (vector 'time-growth f-480 f-240) pairs))
          (set! pairs (cons (vector 'prod-fog f-prod-fog f-240) pairs))

          (define f-intact
            (owm-obs-features->flvector
             (make-owm-obs-features #:our-race our-r #:enemy-race en-r
                                    #:elapsed-sec 390.0 #:our-workers 56 #:our-bases 3
                                    #:our-army-val-weighted 2800.0
                                    #:confirmed-enemy-resources-killed 0.0
                                    #:confirmed-enemy-workers-killed 0.0
                                    #:confirmed-enemy-bases 2 #:stale-unscouted-pads 3)))
          (define f-crippled
            (owm-obs-features->flvector
             (make-owm-obs-features #:our-race our-r #:enemy-race en-r
                                    #:elapsed-sec 390.0 #:our-workers 56 #:our-bases 3
                                    #:our-army-val-weighted 2800.0
                                    #:confirmed-enemy-resources-killed 3200.0
                                    #:confirmed-enemy-workers-killed 22.0
                                    #:confirmed-enemy-bases 2 #:stale-unscouted-pads 3)))
          (set! pairs (cons (vector 'attrition-drop f-intact f-crippled) pairs)))
        (list->vector pairs)))
    (define n-mono (vector-length mono-pairs))

    ;; Visible-army ceteris-paribus monotonicity pairs across all 9 matchups:
    ;; Seeing larger visible enemy army (0 < 600 < 1500 < 3000) must strictly increase p50 & p80.
    (define vis-mono-pairs
      (let ([vpairs '()])
        (for* ([our-r (in-list '(Zerg Terran Protoss))]
               [en-r  (in-list '(Zerg Terran Protoss))]
               [vpr   (in-list '((600.0 . 0.0) (1500.0 . 600.0) (3000.0 . 1500.0)))])
          (define v-hi (car vpr))
          (define v-lo (cdr vpr))
          (define (mk-vis-f v)
            (owm-obs-features->flvector
             (make-owm-obs-features #:our-race our-r #:enemy-race en-r
                                    #:elapsed-sec 420.0 #:our-workers 62 #:our-bases 4
                                    #:our-army-val-weighted 3500.0
                                    #:confirmed-enemy-bases 2 #:stale-unscouted-pads 2
                                    #:visible-enemy-army-val-weighted v
                                    #:fog-retained-army-val-weighted v)))
          (set! vpairs (cons (vector v-hi (mk-vis-f v-hi) v-lo (mk-vis-f v-lo)) vpairs)))
        (list->vector vpairs)))
    (define n-vis-mono (vector-length vis-mono-pairs))

    ;; 1-base high-facility T1 flood anchors (#5180949 CtrlZedTerran 1-base 4..6-Rax 0-upg Marine flood)
    ;; Prevents extrapolating 3 bases / 63 workers from 1-base multi-Barracks / multi-Gateway floods.
    (define flood-1b-anchors
      (let ([ancs '()])
        (for* ([our-r (in-list '(Protoss Terran Zerg))]
               [en-r  (in-list '(Terran Protoss))]
               [sec   (in-list '(330.0 420.0 510.0))]
               [prim  (in-list '(4.0 6.0))])
          (define vis-v (fl+ 1450.0 (fl* 2.5 (fl- sec 240.0))))
          (define ret-v (fl+ 1750.0 (fl* 2.5 (fl- sec 240.0))))
          (for ([cfg (in-list '((1.0 1.0 0.68 35.0  24.0 1.05 1.5)
                                (1.0 1.0 0.00 35.0  24.0 1.05 1.5)
                                (1.0 0.0 0.45 115.0 24.0 1.15 1.5)))])
            (define cb (list-ref cfg 0))
            (define emp (list-ref cfg 1))
            (define agg (list-ref cfg 2))
            (define dth (list-ref cfg 3))
            (define nd (cond [(> emp 0.0) (- sec 110.0)] [(and (= cb 1.0) (> agg 0.0)) 65.0] [else 0.0]))
            (define xf
              (owm-obs-features->flvector
               (make-owm-obs-features
                #:our-race our-r #:enemy-race en-r
                #:elapsed-sec sec #:our-workers 44.0 #:our-bases 2.0
                #:our-army-val-weighted 1350.0
                #:own-total-resources-lost 1400.0
                #:confirmed-enemy-resources-killed 450.0
                #:confirmed-enemy-bases cb
                #:recent-confirmed-empty-pads emp
                #:stale-unscouted-pads 3.0
                #:confirmed-enemy-gases 1.0
                #:decayed-seen-enemy-workers 0.0
                #:seen-primary-prod prim
                #:seen-tech-prod (if (= cb 2.0) 2.0 1.0)
                #:seen-tech-tier 0.5
                #:seen-enemy-upgrades 0.0
                #:visible-enemy-army-val-weighted vis-v
                #:fog-retained-army-val-weighted ret-v
                #:dt-since-enemy-main-or-nat-seen dth
                #:dt-since-enemy-combat-seen 3.0
                #:nat-delay-sec nd
                #:early-aggro-signal agg)))
            (set! ancs (cons (vector xf (list-ref cfg 4) (list-ref cfg 5) (list-ref cfg 6)) ancs))))
        ;; Zerg 6m..8m Roach-Hydra + Lair macro expansion anchors (#5184704 anti-1b-collapse)
        (for* ([our-r (in-list '(Protoss Terran Zerg))]
               [sec   (in-list '(360.0 440.0 520.0))]
               [cb    (in-list '(1.0 2.0))])
          (define xf-z
            (owm-obs-features->flvector
             (make-owm-obs-features
              #:our-race our-r #:enemy-race 'Zerg
              #:elapsed-sec sec #:our-workers 48.0 #:our-bases 2.0
              #:our-army-val-weighted 1400.0
              #:confirmed-enemy-bases cb #:recent-confirmed-empty-pads 0.0
              #:stale-unscouted-pads (- 5.0 cb) #:confirmed-enemy-gases 1.0
              #:seen-zerg-foundation-bldgs 5.0 #:seen-primary-prod 1.0
              #:seen-tech-prod 2.0 #:seen-tech-tier 0.5 #:seen-enemy-upgrades 2.0
              #:visible-enemy-army-val-weighted 1600.0 #:fog-retained-army-val-weighted 1800.0
              #:dt-since-enemy-main-or-nat-seen 275.0 #:dt-since-enemy-combat-seen 5.0
              #:nat-delay-sec 0.0 #:early-aggro-signal 0.0)))
          (set! ancs (cons (vector xf-z 56.0 3.25 4.2) ancs)))
        (list->vector ancs)))
    (define n-flood-ancs (vector-length flood-1b-anchors))

    (define smp-vec (list->vector train-samples))
    (define n-smp (vector-length smp-vec))
    (define idx-vec (for/vector ([i (in-range n-smp)]) i))
    (define step 0)

    (for ([ep (in-range 1 (add1 epochs))])
      ;; Fisher-Yates shuffle
      (for ([i (in-range (sub1 n-smp) 0 -1)])
        (define j (random (add1 i)))
        (define tmp (vector-ref idx-vec i))
        (vector-set! idx-vec i (vector-ref idx-vec j))
        (vector-set! idx-vec j tmp))

      ;; Cosine learning-rate schedule
      (define prog (/ (exact->inexact (sub1 ep)) (exact->inexact (max 1 epochs))))
      (define lr (* base-lr (+ 0.12 (* 0.88 0.5 (+ 1.0 (cos (* pi prog)))))))

      (let bloop ([start 0])
        (when (< start n-smp)
          (define end (min n-smp (+ start batch-size)))
          (define inv-b (/ 1.0 (exact->inexact (max 1 (- end start)))))
          (for ([gv (in-list all-g)])
            (for ([k (in-range (flvector-length gv))])
              (flvector-set! gv k 0.0)))

          (for ([bi (in-range start end)])
            (define smp (vector-ref smp-vec (vector-ref idx-vec bi)))
            (define x (owm-replay-sample-x-vec smp))
            (define sw (fl* inv-b (owm-replay-sample-sample-weight smp)))
            ;; Extra emphasis on midgame fog states + extreme specialist compositions
            (define fog-boost
              (if (and (>= (owm-replay-sample-sec smp) 300.0)
                       (<= (owm-replay-sample-sec smp) 600.0)
                       (< (owm-replay-sample-vis-army-w smp) 400.0))
                  1.35
                  1.0))
            (define tc-smp (owm-replay-sample-true-clades-vec smp))
            (define ya-smp (owm-replay-sample-true-army-w smp))
            (define spec-boost
              (cond
                [(and (fl<= (owm-replay-sample-true-bases smp) 1.0)
                      (fl>= (owm-replay-sample-sec smp) 200.0)
                      (fl>= ya-smp 500.0))
                 2.65]
                [(and (fl>= (owm-replay-sample-seen-prod smp) 4.0)
                      (fl< (owm-replay-sample-vis-army-w smp) 200.0)
                      (fl>= (owm-replay-sample-sec smp) 360.0)
                      (fl>= ya-smp 2200.0))
                 1.65]
                [(and (fl>= ya-smp 450.0)
                      (or (fl>= (flvector-ref tc-smp 4) 0.25)
                          (fl>= (flvector-ref tc-smp 2) 0.30)
                          (fl>= (flvector-ref tc-smp 3) 0.35)
                          (fl>= ya-smp 7000.0)
                          (and (eq? (owm-replay-sample-enemy-race smp) 'Zerg)
                               (fl>= (owm-replay-sample-conf-bases smp) 4.0)
                               (fl<= (owm-replay-sample-conf-gases smp) 3.0)
                               (fl>= (flvector-ref tc-smp 0) 0.70))
                          (and (eq? (owm-replay-sample-enemy-race smp) 'Terran)
                               (fl>= (flvector-ref x 31) 0.70)
                               (fl>= (flvector-ref tc-smp 0) 0.75))))
                 1.25]
                [else 1.0]))
            (define eff-w (fl* sw (fl* fog-boost spec-boost)))
            (define eff-w-p50 inv-b)

            (fwd-into-bufs! x)
            (for ([k (in-range OWM-STATE-OUT-DIM)]) (flvector-set! dz-buf k 0.0))

            (define ag
              (compute-owm-alive-gate
               #:scouted-enemy-main? (owm-replay-sample-scouted-main? smp)
               #:confirmed-bases (owm-replay-sample-conf-bases smp)
               #:seen-prod-count (owm-replay-sample-seen-prod smp)))

            ;; Head 0: workers
            (define s0 (flsigmoid-s (flvector-ref z-buf 0)))
            (define w-pred (fl* ag (fl* 90.0 s0)))
            (define gw0 (huber-grad w-pred (owm-replay-sample-true-workers smp) 5.0))
            (flvector-set! dz-buf 0
                           (fl* eff-w (fl* 0.035 (fl* gw0 (fl* ag (fl* 90.0 (fl* s0 (fl- 1.0 s0))))))))

            ;; Head 1: bases
            (define conf-b (owm-replay-sample-conf-bases smp))
            (define yb (owm-replay-sample-true-bases smp))
            (define s1 (flsigmoid-s (flvector-ref z-buf 1)))
            (define b-raw (fl* ag (fl* 8.0 s1)))
            (define b-pred (flmax conf-b b-raw))
            (define gb-tot
              (fl+ (fl* 0.30 (huber-grad b-raw yb 0.40))
                   (if (fl>= b-raw conf-b) (fl* 0.70 (huber-grad b-pred yb 0.40)) 0.0)))
            (flvector-set! dz-buf 1
                           (fl* eff-w (fl* 0.28 (fl* gb-tot (fl* ag (fl* 8.0 (fl* s1 (fl- 1.0 s1))))))))

            ;; Head 2: gases
            (define conf-g (owm-replay-sample-conf-gases smp))
            (define yg (owm-replay-sample-true-gases smp))
            (define s2 (flsigmoid-s (flvector-ref z-buf 2)))
            (define g-raw (fl* ag (fl* 12.0 s2)))
            (define g-pred (flmax conf-g g-raw))
            (define gg-tot
              (fl+ (fl* 0.30 (huber-grad g-raw yg 0.60))
                   (if (fl>= g-raw conf-g) (fl* 0.70 (huber-grad g-pred yg 0.60)) 0.0)))
            (flvector-set! dz-buf 2
                           (fl* eff-w (fl* 0.18 (fl* gg-tot (fl* ag (fl* 12.0 (fl* s2 (fl- 1.0 s2))))))))

            ;; Head 3: army-val-p50 (pinball tau=0.50 in log1p(unseen) + log(army+200) + linear/3000)
            (define vis-w (owm-replay-sample-vis-army-w smp))
            (define ya (owm-replay-sample-true-army-w smp))
            (define z3 (flvector-ref z-buf 3))
            (define sp3 (flsoftplus-s z3))
            (define u50 (flclamp sp3 0.0 9.8))
            (define du50-dz3 (if (fl< sp3 9.8) (flsigmoid-s z3) 0.0))
            (define exp-u50 (flexp u50))
            (define unseen50 (fl* ag (fl- exp-u50 1.0)))
            (define p50 (fl+ vis-w unseen50))
            (define dp50-du50 (fl* ag exp-u50))

            (define y-unseen-log (fllog (fl+ 1.0 (flmax 0.0 (fl- ya vis-w)))))
            (define pred-unseen-log (fllog (fl+ 1.0 unseen50)))
            (define g-u50-log
              (fl* 0.15 (fl* (smooth-pinball-grad pred-unseen-log y-unseen-log 0.50 0.03)
                             (fl/ dp50-du50 (fl+ 1.0 unseen50)))))
            (define g-lp50
              (fl* 0.45 (fl* (smooth-pinball-grad (fllog (fl+ p50 200.0)) (fllog (fl+ ya 200.0)) 0.50 0.02)
                             (fl/ dp50-du50 (fl+ p50 200.0)))))
            (define g-lin50
              (fl* 3.20 (fl* (smooth-pinball-grad (fl/ p50 3000.0) (fl/ ya 3000.0) 0.50 0.02)
                             (fl/ dp50-du50 3000.0))))
            (flvector-set! dz-buf 3
                           (fl* eff-w-p50 (fl* 1.45 (fl* (fl+ g-u50-log (fl+ g-lp50 g-lin50)) du50-dz3))))

            ;; Head 4: army-val-p80 (pinball tau=0.80 vs true_army_val, p50 detached)
            (define z4 (flvector-ref z-buf 4))
            (define sp4 (flsoftplus-s z4))
            (define u80 (flclamp sp4 0.0 9.5))
            (define du80-dz4 (if (fl< sp4 9.5) (flsigmoid-s z4) 0.0))
            (define exp-u80 (flexp u80))
            (define spread80 (fl* ag (fl- exp-u80 1.0)))
            (define p80 (fl+ p50 spread80))
            (define dp80-du80 (fl* ag exp-u80))

            (define tau80 (if (fl< vis-w 400.0) 0.865 0.80))
            (define g-lp80
              (fl* (smooth-pinball-grad (fllog (fl+ p80 200.0)) (fllog (fl+ ya 200.0)) tau80 0.02)
                   (fl/ dp80-du80 (fl+ p80 200.0))))
            (define g-lin80
              (fl* 0.45 (fl* (smooth-pinball-grad (fl/ p80 3000.0) (fl/ ya 3000.0) tau80 0.02)
                             (fl/ dp80-du80 3000.0))))
            (flvector-set! dz-buf 4
                           (fl* eff-w (fl* 1.50 (fl* (fl+ g-lp80 g-lin80) du80-dz4))))

            ;; Head 5: unweighted ratio (when true_army_w > 25)
            (when (fl> ya 25.0)
              (define r-true (flclamp (fl/ (owm-replay-sample-true-army-unw smp) ya)
                                      0.6666666666666666 1.0))
              (define s5 (flsigmoid-s (flvector-ref z-buf 5)))
              (define r-pred (fl+ 0.6666666666666666 (fl* 0.3333333333333333 s5)))
              (define gr5 (huber-grad r-pred r-true 0.03))
              (flvector-set! dz-buf 5
                             (fl* eff-w (fl* 0.45 (fl* gr5 (fl* 0.3333333333333333 (fl* s5 (fl- 1.0 s5))))))))

            ;; Head 6: upgrades
            (define seen-u (owm-replay-sample-seen-upgs smp))
            (define yu (owm-replay-sample-true-upgs smp))
            (define s6 (flsigmoid-s (flvector-ref z-buf 6)))
            (define u-raw (fl* 9.0 s6))
            (define u-pred (flmax seen-u u-raw))
            (define gu-tot
              (fl+ (fl* 0.30 (huber-grad u-raw yu 0.40))
                   (if (fl>= u-raw seen-u) (fl* 0.70 (huber-grad u-pred yu 0.40)) 0.0)))
            (flvector-set! dz-buf 6
                           (fl* eff-w (fl* 0.22 (fl* gu-tot (fl* 9.0 (fl* s6 (fl- 1.0 s6)))))))

            ;; Heads 7..11: 5-clade cross-entropy
            (define clade-w (flmin 1.0 (fl/ ya 300.0)))
            (when (fl> clade-w 0.01)
              (define c0 (flvector-ref z-buf 7))
              (define c1 (flvector-ref z-buf 8))
              (define c2 (flvector-ref z-buf 9))
              (define c3 (flvector-ref z-buf 10))
              (define c4 (flvector-ref z-buf 11))
              (define cmax (flmax (flmax (flmax c0 c1) (flmax c2 c3)) c4))
              (define e0 (flexp (flclamp (fl- c0 cmax) -40.0 0.0)))
              (define e1 (flexp (flclamp (fl- c1 cmax) -40.0 0.0)))
              (define e2 (flexp (flclamp (fl- c2 cmax) -40.0 0.0)))
              (define e3 (flexp (flclamp (fl- c3 cmax) -40.0 0.0)))
              (define e4 (flexp (flclamp (fl- c4 cmax) -40.0 0.0)))
              (define es (flmax 1e-15 (fl+ (fl+ (fl+ e0 e1) (fl+ e2 e3)) e4)))
              (define tc (owm-replay-sample-true-clades-vec smp))
              (define cw (fl* eff-w (fl* 0.65 clade-w)))
              (flvector-set! dz-buf 7  (fl* cw (fl- (fl/ e0 es) (flvector-ref tc 0))))
              (flvector-set! dz-buf 8  (fl* cw (fl- (fl/ e1 es) (flvector-ref tc 1))))
              (flvector-set! dz-buf 9  (fl* cw (fl- (fl/ e2 es) (flvector-ref tc 2))))
              (flvector-set! dz-buf 10 (fl* cw (fl- (fl/ e3 es) (flvector-ref tc 3))))
              (flvector-set! dz-buf 11 (fl* cw (fl- (fl/ e4 es) (flvector-ref tc 4)))))

            (bwd-from-dz! x))

          ;; Mild ceteris-paribus monotonicity hinge on 1 pair per minibatch
          (define mp (vector-ref mono-pairs (modulo (quotient start batch-size) n-mono)))
          (define mp-kind (vector-ref mp 0))
          (define x-hi (vector-ref mp 1))
          (define x-lo (vector-ref mp 2))
          (fwd-into-bufs! x-hi)
          (define z0-hi (flvector-ref z-buf 0))
          (define z1-hi (flvector-ref z-buf 1))
          (define z3-hi (flvector-ref z-buf 3))
          (fwd-into-bufs! x-lo)
          (define z0-lo (flvector-ref z-buf 0))
          (define z1-lo (flvector-ref z-buf 1))
          (define z3-lo (flvector-ref z-buf 3))
          (define viol0 (fl- 0.35 (fl- z0-hi z0-lo)))
          (define viol1 (if (eq? mp-kind 'time-growth) (fl- 0.35 (fl- z1-hi z1-lo)) 0.0))
          (define viol3 (fl- (if (eq? mp-kind 'prod-fog) 1.62 0.45) (fl- z3-hi z3-lo)))
          (when (or (fl> viol0 0.0) (fl> viol1 0.0) (fl> viol3 0.0))
            (for ([k (in-range OWM-STATE-OUT-DIM)]) (flvector-set! dz-buf k 0.0))
            (when (fl> viol0 0.0) (flvector-set! dz-buf 0 (fl* inv-b 0.45)))
            (when (fl> viol1 0.0) (flvector-set! dz-buf 1 (fl* inv-b 0.45)))
            (when (fl> viol3 0.0) (flvector-set! dz-buf 3 (fl* inv-b 0.55)))
            ;; Currently buffered on `x-lo` (+ gradient pushes `x-lo` down)
            (bwd-from-dz! x-lo)
            ;; Re-buffer `x-hi` (- gradient pushes `x-hi` up)
            (fwd-into-bufs! x-hi)
            (for ([k (in-range OWM-STATE-OUT-DIM)])
              (flvector-set! dz-buf k (fl- 0.0 (flvector-ref dz-buf k))))
            (bwd-from-dz! x-hi))

          ;; Visible-army p50 & p80 monotonicity hinge (1 pair per minibatch)
          (let* ([vmp (vector-ref vis-mono-pairs (modulo (quotient start batch-size) n-vis-mono))]
                 [v-hi (vector-ref vmp 0)]
                 [vx-hi (vector-ref vmp 1)]
                 [v-lo (vector-ref vmp 2)]
                 [vx-lo (vector-ref vmp 3)])
            (fwd-into-bufs! vx-hi)
            (define u50-hi (flclamp (flsoftplus-s (flvector-ref z-buf 3)) 0.0 9.8))
            (define u80-hi (flclamp (flsoftplus-s (flvector-ref z-buf 4)) 0.0 9.5))
            (define p50-hi (fl+ v-hi (fl- (flexp u50-hi) 1.0)))
            (define p80-hi (fl+ p50-hi (fl- (flexp u80-hi) 1.0)))
            (fwd-into-bufs! vx-lo)
            (define u50-lo (flclamp (flsoftplus-s (flvector-ref z-buf 3)) 0.0 9.8))
            (define u80-lo (flclamp (flsoftplus-s (flvector-ref z-buf 4)) 0.0 9.5))
            (define p50-lo (fl+ v-lo (fl- (flexp u50-lo) 1.0)))
            (define p80-lo (fl+ p50-lo (fl- (flexp u80-lo) 1.0)))
            (define v50 (fl- 180.0 (fl- p50-hi p50-lo)))
            (define v80 (fl- 180.0 (fl- p80-hi p80-lo)))
            (when (or (fl> v50 0.0) (fl> v80 0.0))
              (for ([k (in-range OWM-STATE-OUT-DIM)]) (flvector-set! dz-buf k 0.0))
              (when (or (fl> v50 0.0) (fl> v80 0.0))
                (flvector-set! dz-buf 3 (fl* inv-b 0.45)))
              (when (fl> v80 0.0)
                (flvector-set! dz-buf 4 (fl* inv-b 0.45)))
              (bwd-from-dz! vx-lo)
              (fwd-into-bufs! vx-hi)
              (for ([k (in-range OWM-STATE-OUT-DIM)])
                (flvector-set! dz-buf k (fl- 0.0 (flvector-ref dz-buf k))))
              (bwd-from-dz! vx-hi)))

          ;; 1-base high-facility 0-upgrade unit-flood economy anchor (2 samples per minibatch)
          (for ([foff (in-list '(0 1))])
            (define fa
              (vector-ref flood-1b-anchors
                          (modulo (+ (* 2 (quotient start batch-size)) foff) n-flood-ancs)))
            (define xf-a (vector-ref fa 0))
            (fwd-into-bufs! xf-a)
            (for ([k (in-range OWM-STATE-OUT-DIM)]) (flvector-set! dz-buf k 0.0))
            (define fs0 (flsigmoid-s (flvector-ref z-buf 0)))
            (define fs1 (flsigmoid-s (flvector-ref z-buf 1)))
            (define fs2 (flsigmoid-s (flvector-ref z-buf 2)))
            (define fw-wt (fl* inv-b 1.10))
            (flvector-set! dz-buf 0
                           (fl* fw-wt (fl* 0.045 (fl* (huber-grad (fl* 90.0 fs0) (vector-ref fa 1) 4.0)
                                                      (fl* 90.0 (fl* fs0 (fl- 1.0 fs0)))))))
            (flvector-set! dz-buf 1
                           (fl* fw-wt (fl* 0.35 (fl* (huber-grad (fl* 8.0 fs1) (vector-ref fa 2) 0.30)
                                                     (fl* 8.0 (fl* fs1 (fl- 1.0 fs1)))))))
            (flvector-set! dz-buf 2
                           (fl* fw-wt (fl* 0.20 (fl* (huber-grad (fl* 12.0 fs2) (vector-ref fa 3) 0.50)
                                                     (fl* 12.0 (fl* fs2 (fl- 1.0 fs2)))))))
            (bwd-from-dz! xf-a))

          (set! step (add1 step))
          (for ([p (in-list all-p)]
                [g (in-list all-g)]
                [m (in-list all-m)]
                [v (in-list all-v)]
                [anc (in-list all-anchors)]
                [is-bias? (in-list '(#f #t #f #t #f #t #f))]
                #:when (or (not heads) (eq? p w-skip) (eq? p b-out) (eq? p w3)))
            (adam-step! p g m v step lr (if is-bias? (* 0.05 l2-decay) l2-decay) anc))
          (bloop end))))

    ;; Post-hoc 1-D conformal bias calibration of `b-out[3]` (L1 median) & `b-out[4]` (`z_spread_80`)
    ;; Fit on training games only. Local specialist opponents can skew both
    ;; intercepts, so allow fine-tuning without this extra adjustment.
    (unless heads
      (define vis-vec (make-flvector n-smp 0.0))
      (define z3nb-vec (make-flvector n-smp 0.0))
      (define p50-vec (make-flvector n-smp 0.0))
      (define z4nb-vec (make-flvector n-smp 0.0))
      (define ag-vec (make-flvector n-smp 0.0))
      (define ya-vec (make-flvector n-smp 0.0))
      (define fog-vec (make-bytes n-smp 0))
      (define fog-tot 0)
      (define b3-init (flvector-ref b-out 3))
      (define b4-init (flvector-ref b-out 4))
      (for ([s (in-list train-samples)]
            [idx (in-naturals 0)])
        (fwd-into-bufs! (owm-replay-sample-x-vec s))
        (define ag
          (compute-owm-alive-gate
           #:scouted-enemy-main? (owm-replay-sample-scouted-main? s)
           #:confirmed-bases (owm-replay-sample-conf-bases s)
           #:seen-prod-count (owm-replay-sample-seen-prod s)))
        (flvector-set! vis-vec idx (owm-replay-sample-vis-army-w s))
        (flvector-set! z3nb-vec idx (fl- (flvector-ref z-buf 3) b3-init))
        (flvector-set! z4nb-vec idx (fl- (flvector-ref z-buf 4) b4-init))
        (flvector-set! ag-vec idx ag)
        (flvector-set! ya-vec idx (owm-replay-sample-true-army-w s))
        (when (and (fl>= (owm-replay-sample-sec s) 360.0)
                   (fl<= (owm-replay-sample-sec s) 540.0)
                   (fl< (owm-replay-sample-vis-army-w s) 400.0))
          (bytes-set! fog-vec idx 1)
          (set! fog-tot (add1 fog-tot))))
      (define best-b3 b3-init)
      (define best-l1 +inf.0)
      (for ([k (in-range -50 31)])
        (define cand-b3 (fl+ b3-init (fl* 0.01 (exact->inexact k))))
        (define l1-sum
          (for/fold ([acc 0.0]) ([idx (in-range n-smp)])
            (define u50 (flclamp (flsoftplus-s (fl+ (flvector-ref z3nb-vec idx) cand-b3)) 0.0 9.8))
            (define p50 (fl+ (flvector-ref vis-vec idx) (fl* (flvector-ref ag-vec idx) (fl- (flexp u50) 1.0))))
            (fl+ acc (flabs (fl- p50 (flvector-ref ya-vec idx))))))
        (when (fl< l1-sum best-l1)
          (set! best-l1 l1-sum)
          (set! best-b3 cand-b3)))
      (flvector-set! b-out 3 best-b3)
      (for ([idx (in-range n-smp)])
        (define u50 (flclamp (flsoftplus-s (fl+ (flvector-ref z3nb-vec idx) best-b3)) 0.0 9.8))
        (flvector-set! p50-vec idx (fl+ (flvector-ref vis-vec idx) (fl* (flvector-ref ag-vec idx) (fl- (flexp u50) 1.0)))))
      (for ([_ (in-range 22)])
        (define b4 (flvector-ref b-out 4))
        (define cov-cnt 0)
        (define fog-cov-cnt 0)
        (for ([idx (in-range n-smp)])
          (define u80 (flclamp (flsoftplus-s (fl+ (flvector-ref z4nb-vec idx) b4)) 0.0 9.5))
          (define p80 (fl+ (flvector-ref p50-vec idx)
                           (fl* (flvector-ref ag-vec idx) (fl- (flexp u80) 1.0))))
          (when (fl<= (flvector-ref ya-vec idx) p80)
            (set! cov-cnt (add1 cov-cnt))
            (when (= (bytes-ref fog-vec idx) 1)
              (set! fog-cov-cnt (add1 fog-cov-cnt)))))
        (define cov (/ (exact->inexact cov-cnt) (exact->inexact (max 1 n-smp))))
        (define fog-cov (/ (exact->inexact fog-cov-cnt) (exact->inexact (max 1 fog-tot))))
        (define blend-cov (+ (* 0.65 cov) (* 0.35 fog-cov)))
        (define gap (- 0.854 blend-cov))
        (when (> (abs gap) 0.002)
          (flvector-set! b-out 4 (fl+ b4 (* 1.8 gap))))))
    (owm-net-weights w-skip b-out w1 b1 w2 b2 w3)))

;; -----------------------------------------------------------------------------
;; 7. Held-Out Validation Metrics & Weights File Emitter
;; -----------------------------------------------------------------------------

(define (median-of-list xs)
  (if (null? xs)
      0.0
      (let* ([sv (list->vector (sort xs <))]
             [n (vector-length sv)]
             [mid (quotient n 2)])
        (if (odd? n)
            (vector-ref sv mid)
            (* 0.5 (+ (vector-ref sv (sub1 mid)) (vector-ref sv mid)))))))

(define (evaluate-owm-dataset-metrics samples pred-fn)
  (define n (length samples))
  (if (= n 0)
      (hasheq 'n_samples 0)
      (let ()
        (define army-abs-errs '())
        (define army-rel-errs '())
        (define army-lp-sq-sum 0.0)
        (define p80-hit-cnt 0)
        (define p50-hit-cnt 0)
        (define wk-abs-sum 0.0)
        (define base-abs-sum 0.0)
        (define gas-abs-sum 0.0)
        (define upg-abs-sum 0.0)
        (define unw-abs-sum 0.0)
        (define kl-sum 0.0)
        (define kl-cnt 0)

        ;; Pre-contact midgame fog slice: t in [360s, 540s] and visible_enemy_army_val < 400
        (define fog-abs-errs '())
        (define fog-rel-errs '())
        (define fog-lp-sq-sum 0.0)
        (define fog-p80-hits 0)
        (define fog-cnt 0)

        (for ([s (in-list samples)])
          (define pr (pred-fn s))
          (define p50 (owm-state-prediction-army-val-p50 pr))
          (define p80 (owm-state-prediction-army-val-p80 pr))
          (define ya  (owm-replay-sample-true-army-w s))
          (define abs-e (flabs (fl- p50 ya)))
          (define rel-e (fl/ abs-e (flmax 200.0 ya)))
          (define lp-e  (fllog (fl/ (fl+ p50 200.0) (fl+ ya 200.0))))

          (set! army-abs-errs (cons abs-e army-abs-errs))
          (set! army-rel-errs (cons rel-e army-rel-errs))
          (set! army-lp-sq-sum (fl+ army-lp-sq-sum (fl* lp-e lp-e)))
          (when (fl<= ya p80) (set! p80-hit-cnt (add1 p80-hit-cnt)))
          (when (fl<= ya p50) (set! p50-hit-cnt (add1 p50-hit-cnt)))

          (set! wk-abs-sum (fl+ wk-abs-sum (flabs (fl- (owm-state-prediction-workers pr)
                                                       (owm-replay-sample-true-workers s)))))
          (set! base-abs-sum (fl+ base-abs-sum (flabs (fl- (owm-state-prediction-bases pr)
                                                           (owm-replay-sample-true-bases s)))))
          (set! gas-abs-sum (fl+ gas-abs-sum (flabs (fl- (owm-state-prediction-gases pr)
                                                         (owm-replay-sample-true-gases s)))))
          (set! upg-abs-sum (fl+ upg-abs-sum (flabs (fl- (owm-state-prediction-upgrades pr)
                                                         (owm-replay-sample-true-upgs s)))))
          (set! unw-abs-sum (fl+ unw-abs-sum (flabs (fl- (owm-state-prediction-army-val-unweighted-p50 pr)
                                                         (owm-replay-sample-true-army-unw s)))))

          (when (fl>= ya 150.0)
            (define cs (owm-state-prediction-clade-shares pr))
            (define tc (owm-replay-sample-true-clades-vec s))
            (define kl
              (for/fold ([acc 0.0])
                        ([k (in-list OWM-CLADE-KEYS)]
                         [idx (in-naturals)])
                (define yk (flvector-ref tc idx))
                (define pk (flmax 1e-6 (to-fl (hash-ref cs k 1e-6))))
                (if (fl> yk 1e-7)
                    (fl+ acc (fl* yk (fllog (fl/ yk pk))))
                    acc)))
            (set! kl-sum (fl+ kl-sum (flmax 0.0 kl)))
            (set! kl-cnt (add1 kl-cnt)))

          (when (and (fl>= (owm-replay-sample-sec s) 360.0)
                     (fl<= (owm-replay-sample-sec s) 540.0)
                     (fl< (owm-replay-sample-vis-army-w s) 400.0))
            (set! fog-cnt (add1 fog-cnt))
            (set! fog-abs-errs (cons abs-e fog-abs-errs))
            (set! fog-rel-errs (cons rel-e fog-rel-errs))
            (set! fog-lp-sq-sum (fl+ fog-lp-sq-sum (fl* lp-e lp-e)))
            (when (fl<= ya p80) (set! fog-p80-hits (add1 fog-p80-hits)))))

        (define n-fl (exact->inexact n))
        (define fog-fl (exact->inexact (max 1 fog-cnt)))
        (hasheq
         'n_samples n
         'army_p50_mae (round-n (/ (apply + army-abs-errs) n-fl) 2)
         'army_p50_median_rel_err (round-n (median-of-list army-rel-errs) 4)
         'army_log_parity_rmse (round-n (sqrt (/ army-lp-sq-sum n-fl)) 4)
         'army_p50_coverage (round-n (/ (exact->inexact p50-hit-cnt) n-fl) 4)
         'army_p80_coverage (round-n (/ (exact->inexact p80-hit-cnt) n-fl) 4)
         'army_unweighted_p50_mae (round-n (/ unw-abs-sum n-fl) 2)
         'worker_mae (round-n (/ wk-abs-sum n-fl) 3)
         'base_mae (round-n (/ base-abs-sum n-fl) 3)
         'gas_mae (round-n (/ gas-abs-sum n-fl) 3)
         'upgrade_mae (round-n (/ upg-abs-sum n-fl) 3)
         'clade_kl_div (round-n (/ kl-sum (exact->inexact (max 1 kl-cnt))) 4)
         'pre_contact_fog_360_540
         (hasheq
          'n_samples fog-cnt
          'army_p50_mae (round-n (if (> fog-cnt 0) (/ (apply + fog-abs-errs) fog-fl) 0.0) 2)
          'army_p50_median_rel_err (round-n (median-of-list fog-rel-errs) 4)
          'army_log_parity_rmse (round-n (if (> fog-cnt 0) (sqrt (/ fog-lp-sq-sum fog-fl)) 0.0) 4)
          'army_p80_coverage (round-n (if (> fog-cnt 0) (/ (exact->inexact fog-p80-hits) fog-fl) 0.0) 4))))))

(define (format-flvector-block name comment vec)
  (define n (flvector-length vec))
  (call-with-output-string
   (lambda (out)
     (fprintf out "(define ~a ; ~a\n  (flvector" name comment)
     (for ([i (in-range n)])
       (if (= (modulo i 8) 0)
           (fprintf out "\n   ")
           (fprintf out " "))
       (fprintf out "~a" (~r (flvector-ref vec i) #:precision '(= 6))))
     (fprintf out "))\n"))))

(define (write-owm-state-weights-file! out-path wts summary-comment)
  (call-with-output-file out-path
    #:exists 'replace
    (lambda (out)
      (fprintf out "#lang racket/base\n\n")
      (fprintf out "(require racket/flonum)\n\n")
      (fprintf out "(provide OWM-STATE-IN-DIM\n")
      (fprintf out "         OWM-STATE-H1-DIM\n")
      (fprintf out "         OWM-STATE-H2-DIM\n")
      (fprintf out "         OWM-STATE-OUT-DIM\n")
      (fprintf out "         OWM-STATE-W-SKIP\n")
      (fprintf out "         OWM-STATE-B-OUT\n")
      (fprintf out "         OWM-STATE-W1\n")
      (fprintf out "         OWM-STATE-B1\n")
      (fprintf out "         OWM-STATE-W2\n")
      (fprintf out "         OWM-STATE-B2\n")
      (fprintf out "         OWM-STATE-W3)\n\n")
      (fprintf out ";; ~a\n" summary-comment)
      (fprintf out "(define OWM-STATE-IN-DIM 32)  ; governor-param: 32 causal opponent-state input features\n")
      (fprintf out "(define OWM-STATE-H1-DIM 48)  ; governor-param: hidden layer 1 width\n")
      (fprintf out "(define OWM-STATE-H2-DIM 32)  ; governor-param: hidden layer 2 width\n")
      (fprintf out "(define OWM-STATE-OUT-DIM 12) ; governor-param: 12 output heads (7 scalar + 5 clade logits)\n\n")
      (display (format-flvector-block "OWM-STATE-W-SKIP" "pro-data: 12x32 linear skip matrix"
                                      (owm-net-weights-w-skip wts)) out)
      (newline out)
      (display (format-flvector-block "OWM-STATE-B-OUT" "pro-data: 12 output biases"
                                      (owm-net-weights-b-out wts)) out)
      (newline out)
      (display (format-flvector-block "OWM-STATE-W1" "pro-data: 48x32 hidden layer 1 matrix"
                                      (owm-net-weights-w1 wts)) out)
      (newline out)
      (display (format-flvector-block "OWM-STATE-B1" "pro-data: 48 hidden layer 1 biases"
                                      (owm-net-weights-b1 wts)) out)
      (newline out)
      (display (format-flvector-block "OWM-STATE-W2" "pro-data: 32x48 hidden layer 2 matrix"
                                      (owm-net-weights-w2 wts)) out)
      (newline out)
      (display (format-flvector-block "OWM-STATE-B2" "pro-data: 32 hidden layer 2 biases"
                                      (owm-net-weights-b2 wts)) out)
      (newline out)
      (display (format-flvector-block "OWM-STATE-W3" "pro-data: 12x32 residual output matrix"
                                      (owm-net-weights-w3 wts)) out))))

(define (format-audit-checkpoint smp wts old-owm-logged)
  (define net-pr (evaluate-sample-with-weights smp wts))
  (define leg-pr (evaluate-legacy-envelope-baseline smp))
  (define cs (owm-state-prediction-clade-shares net-pr))
  (define tc (owm-replay-sample-true-clades-vec smp))
  (hasheq
   'game_id (owm-replay-sample-game-id smp)
   'frame (owm-replay-sample-frame smp)
   'elapsed_sec (round-n (owm-replay-sample-sec smp) 2)
   'our_race (symbol->string (owm-replay-sample-our-race smp))
   'enemy_race (symbol->string (owm-replay-sample-enemy-race smp))
   'in_held_out_val (is-held-out-val-game? (owm-replay-sample-game-id smp))
   'visible_enemy_army_weighted (round-n (owm-replay-sample-vis-army-w smp) 1)
   'retained_enemy_army_weighted (round-n (owm-replay-sample-retained-army-w smp) 1)
   'confirmed_bases (owm-replay-sample-conf-bases smp)
   'confirmed_gases (owm-replay-sample-conf-gases smp)
   'physics_unaccounted_weighted (round-n (owm-replay-sample-unacc-physics-w smp) 1)
   'ground_truth
   (hasheq
    'workers (owm-replay-sample-true-workers smp)
    'bases (owm-replay-sample-true-bases smp)
    'gases (owm-replay-sample-true-gases smp)
    'army_val_alive_weighted (round-n (owm-replay-sample-true-army-w smp) 1)
    'army_val_with_in_progress_weighted (round-n (owm-replay-sample-true-army-ip-w smp) 1)
    'army_val_alive_unweighted (round-n (owm-replay-sample-true-army-unw smp) 1)
    'upgrades (owm-replay-sample-true-upgs smp)
    'clade_shares
    (hasheq 'bio_light (round-n (flvector-ref tc 0) 3)
            'armored_mech_robo (round-n (flvector-ref tc 1) 3)
            'splash_siege (round-n (flvector-ref tc 2) 3)
            'flyer_harass (round-n (flvector-ref tc 3) 3)
            'capital_air (round-n (flvector-ref tc 4) 3)))
   'old_owm_live_logged_army old-owm-logged
   'legacy_envelope_pred
   (hasheq
    'workers (round-n (owm-state-prediction-workers leg-pr) 1)
    'bases (round-n (owm-state-prediction-bases leg-pr) 2)
    'gases (round-n (owm-state-prediction-gases leg-pr) 2)
    'army_val_p50 (round-n (owm-state-prediction-army-val-p50 leg-pr) 1)
    'army_val_p80 (round-n (owm-state-prediction-army-val-p80 leg-pr) 1))
   'owm_state_net_pred
   (hasheq
    'workers (round-n (owm-state-prediction-workers net-pr) 1)
    'bases (round-n (owm-state-prediction-bases net-pr) 2)
    'gases (round-n (owm-state-prediction-gases net-pr) 2)
    'army_val_p50 (round-n (owm-state-prediction-army-val-p50 net-pr) 1)
    'army_val_p80 (round-n (owm-state-prediction-army-val-p80 net-pr) 1)
    'army_val_unweighted_p50 (round-n (owm-state-prediction-army-val-unweighted-p50 net-pr) 1)
    'upgrades (round-n (owm-state-prediction-upgrades net-pr) 2)
    'clade_shares
    (hasheq 'bio_light (round-n (hash-ref cs 'bio-light 0.0) 3)
            'armored_mech_robo (round-n (hash-ref cs 'armored-mech-robo 0.0) 3)
            'splash_siege (round-n (hash-ref cs 'splash-siege 0.0) 3)
            'flyer_harass (round-n (hash-ref cs 'flyer-harass 0.0) 3)
            'capital_air (round-n (hash-ref cs 'capital-air 0.0) 3)))))

;; -----------------------------------------------------------------------------
;; 8. CLI Entrypoint (`racket tools/train-owm-state-net.rkt`)
;; -----------------------------------------------------------------------------

(module+ main
  (define epochs 8)
  (define lr 0.00055)
  (define l2 0.00060)
  (define warm-start? #t)
  (define weights-out "/home/sjaconette/repos/mothman-sc2-bot/lib/neural/owm-state-weights.rkt")
  (define eval-json-out "/tmp/w53_audit/owm_w53_eval.json")
  (define pre-retrain-wts
    (owm-net-weights OWM-STATE-W-SKIP OWM-STATE-B-OUT OWM-STATE-W1 OWM-STATE-B1
                     OWM-STATE-W2 OWM-STATE-B2 OWM-STATE-W3))

  (command-line
   #:program "train-owm-state-net"
   #:once-each
   [("--epochs") ep "Number of training epochs" (set! epochs (max 1 (string->number ep)))]
   [("--lr") l "Base Adam learning rate" (set! lr (string->number l))]
   [("--l2") d "L2 / proximal anchor decay" (set! l2 (string->number d))]
   [("--cold-start") "Train from cold prior+random init" (set! warm-start? #f)]
   [("--weights-out") wp "Output weights .rkt path" (set! weights-out wp)]
   [("--eval-out") ep-json "Output evaluation JSON path" (set! eval-json-out ep-json)])

  (make-directory* (path-only eval-json-out))
  (define t0 (current-inexact-milliseconds))
  (printf "[w31-owm] Discovering Pro + Ladder replays...\n")
  (flush-output)

  (define discovered (discover-all-owm-replays))
  (printf "[w31-owm] Candidate unique replay archives: ~a\n" (length discovered))
  (flush-output)

  (define pro-games-ok 0)
  (define ladder-games-ok 0)
  (define train-games (mutable-set))
  (define val-games (mutable-set))
  (define train-samples '())
  (define val-samples '())

  (for ([rec (in-list discovered)])
    (define gid (vector-ref rec 0))
    (define cohort (vector-ref rec 1))
    (define rpath (vector-ref rec 2))
    (define smps (parse-replay-owm-samples rpath gid cohort))
    (when (and smps (pair? smps))
      (if (eq? cohort 'pro-corpus)
          (set! pro-games-ok (add1 pro-games-ok))
          (set! ladder-games-ok (add1 ladder-games-ok)))
      (if (is-held-out-val-game? gid)
          (begin
            (set-add! val-games gid)
            (set! val-samples (append smps val-samples)))
          (begin
            (set-add! train-games gid)
            (set! train-samples (append smps train-samples))))))

  (set! train-samples (reverse train-samples))
  (set! val-samples (reverse val-samples))
  (define overlap-cnt
    (for/sum ([g (in-set train-games)])
      (if (set-member? val-games g) 1 0)))
  (define t-parse (round-n (/ (- (current-inexact-milliseconds) t0) 1000.0) 2))

  (printf "[w31-owm] Parsed ~a valid 1v1 LotV games (pro=~a, ladder=~a) in ~as\n"
          (+ pro-games-ok ladder-games-ok) pro-games-ok ladder-games-ok t-parse)
  (printf "[w31-owm] Split: train_games=~a (~a windows) | val_games=~a (~a windows) | game_overlap=~a\n"
          (set-count train-games) (length train-samples)
          (set-count val-games) (length val-samples)
          overlap-cnt)
  (flush-output)

  (unless (= overlap-cnt 0)
    (error 'train-owm-state-net "FATAL: non-zero game overlap between train and val!"))

  (define t1 (current-inexact-milliseconds))
  (printf "[w31-owm] Training 32->48->32->12 GELU + Skip OWM State Net for ~a epochs...\n" epochs)
  (flush-output)
  (define trained-wts
    (train-owm-state-weights train-samples
                             #:epochs epochs
                             #:lr lr
                             #:l2 l2
                             #:init-weights (and warm-start? pre-retrain-wts)))
  (define t-train (round-n (/ (- (current-inexact-milliseconds) t1) 1000.0) 2))
  (printf "[w31-owm] Training finished in ~as. Evaluating held-out validation split...\n" t-train)
  (flush-output)

  ;; Evaluate baseline vs trained network on held-out validation split (overall, pro-only, ladder-only)
  (define val-pro (filter (lambda (s) (eq? (owm-replay-sample-cohort-sym s) 'pro-corpus)) val-samples))
  (define val-ladder (filter (lambda (s) (eq? (owm-replay-sample-cohort-sym s) 'ladder-arena)) val-samples))

  (define base-val-all (evaluate-owm-dataset-metrics val-samples evaluate-legacy-envelope-baseline))
  (define pre-val-all  (evaluate-owm-dataset-metrics val-samples (lambda (s) (evaluate-sample-with-weights s pre-retrain-wts))))
  (define net-val-all  (evaluate-owm-dataset-metrics val-samples (lambda (s) (evaluate-sample-with-weights s trained-wts))))
  (define base-val-pro (evaluate-owm-dataset-metrics val-pro evaluate-legacy-envelope-baseline))
  (define pre-val-pro  (evaluate-owm-dataset-metrics val-pro (lambda (s) (evaluate-sample-with-weights s pre-retrain-wts))))
  (define net-val-pro  (evaluate-owm-dataset-metrics val-pro (lambda (s) (evaluate-sample-with-weights s trained-wts))))
  (define base-val-lad (evaluate-owm-dataset-metrics val-ladder evaluate-legacy-envelope-baseline))
  (define pre-val-lad  (evaluate-owm-dataset-metrics val-ladder (lambda (s) (evaluate-sample-with-weights s pre-retrain-wts))))
  (define net-val-lad  (evaluate-owm-dataset-metrics val-ladder (lambda (s) (evaluate-sample-with-weights s trained-wts))))
  (define net-train-all (evaluate-owm-dataset-metrics train-samples (lambda (s) (evaluate-sample-with-weights s trained-wts))))

  ;; Audit #5176680 and #5176681 held-out replays
  (define rep-680 "/tmp/prod_replays_w30/raw/5176680_Mothman-Z2_vs_CutterSlayer.SC2Replay")
  (define rep-681 "/tmp/prod_replays_w30/raw/5176681_Mothman-P2_vs_CutterSlayer.SC2Replay")
  (define audit-680
    (if (file-exists? rep-680)
        (let ([cks (audit-replay-checkpoints rep-680 "match:5176680" "Mothman-Z2" '(10304 10752 11200))])
          (if (and cks (pair? cks))
              (for/list ([ck (in-list cks)]
                         [old-v (in-list '(1670 1746 1825))])
                (format-audit-checkpoint ck trained-wts old-v))
              '()))
        '()))
  (define audit-681
    (if (file-exists? rep-681)
        (let ([cks (audit-replay-checkpoints rep-681 "match:5176681" "Mothman-P2" '(8960 10192 10304 10752 10780))])
          (if (and cks (pair? cks))
              (for/list ([ck (in-list cks)]
                         [old-v (in-list '(1274 1624 1671 746 746))])
                (format-audit-checkpoint ck trained-wts old-v))
              '()))
        '()))

  (define hdr-comment
    (format "Trained Causal OWM State Predictor Weights (pro_games=~a ladder_games=~a train_win=~a val_win=~a val_army_mae=~a->~a fog_mae=~a->~a p80_cov=~a)"
            pro-games-ok ladder-games-ok
            (length train-samples) (length val-samples)
            (hash-ref base-val-all 'army_p50_mae)
            (hash-ref net-val-all 'army_p50_mae)
            (hash-ref (hash-ref base-val-all 'pre_contact_fog_360_540) 'army_p50_mae)
            (hash-ref (hash-ref net-val-all 'pre_contact_fog_360_540) 'army_p50_mae)
            (hash-ref net-val-all 'army_p80_coverage)))

  (write-owm-state-weights-file! weights-out trained-wts hdr-comment)
  (printf "[w31-owm] Wrote trained weights to ~a\n" weights-out)

  ;; Also evaluate exact live `[SCBOT_OWM]` logged causal states on #5176680 and #5176681
  (define (eval-live-owm-state label our-r en-r frame-num our-w our-b our-army conf-b conf-g
                               prim-p tech-p ret-w old-owm-arm true-alive-w true-ip-w)
    (define sec (/ (exact->inexact frame-num) 22.4))
    (define f
      (make-owm-obs-features
       #:our-race our-r #:enemy-race en-r
       #:elapsed-sec sec #:our-workers our-w #:our-bases our-b
       #:our-army-val-weighted our-army
       #:own-total-resources-lost 300.0
       #:confirmed-enemy-resources-killed 125.0
       #:confirmed-enemy-workers-killed 0.0
       #:confirmed-enemy-bases conf-b
       #:stale-unscouted-pads (max 1.0 (- 5.0 conf-b))
       #:confirmed-enemy-gases conf-g
       #:seen-primary-prod prim-p #:seen-tech-prod tech-p
       #:seen-tech-tier (if (> tech-p 0) 0.5 0.0)
       #:visible-enemy-army-val-weighted 0.0
       #:fog-retained-army-val-weighted ret-w
       #:dt-since-enemy-main-or-nat-seen 120.0
       #:dt-since-enemy-combat-seen 110.0))
    (define z
      (evaluate-owm-state-raw-logits-with-weights
       f
       (owm-net-weights-w-skip trained-wts)
       (owm-net-weights-b-out trained-wts)
       (owm-net-weights-w1 trained-wts)
       (owm-net-weights-b1 trained-wts)
       (owm-net-weights-w2 trained-wts)
       (owm-net-weights-b2 trained-wts)
       (owm-net-weights-w3 trained-wts)))
    (define pr
      (decode-owm-state-logits
       z
       #:visible-army-val-weighted 0.0
       #:visible-army-val-unweighted 0.0
       #:confirmed-bases conf-b
       #:confirmed-gases conf-g
       #:seen-prod-count (+ prim-p tech-p)
       #:scouted-enemy-main? #t
       #:seen-upgrades 0.0))
    (hasheq 'label label
            'frame frame-num
            'elapsed_sec (round-n sec 2)
            'old_owm_live_logged_army old-owm-arm
            'true_alive_army_weighted true-alive-w
            'true_with_in_progress_weighted true-ip-w
            'owm_state_net_p50 (round-n (owm-state-prediction-army-val-p50 pr) 1)
            'owm_state_net_p80 (round-n (owm-state-prediction-army-val-p80 pr) 1)
            'owm_state_net_unweighted_p50 (round-n (owm-state-prediction-army-val-unweighted-p50 pr) 1)
            'owm_state_net_workers (round-n (owm-state-prediction-workers pr) 1)
            'owm_state_net_bases (round-n (owm-state-prediction-bases pr) 2)
            'owm_state_net_gases (round-n (owm-state-prediction-gases pr) 2)))

  (define (eval-extreme-comp-probe label our-r en-r sec our-w our-b our-army conf-b conf-g
                                   prim-p tech-p tier upgs vis-w vis-unw ret-w unacc-w aggro)
    (define f
      (make-owm-obs-features
       #:our-race our-r #:enemy-race en-r
       #:elapsed-sec sec #:our-workers our-w #:our-bases our-b
       #:our-army-val-weighted our-army
       #:confirmed-enemy-bases conf-b
       #:stale-unscouted-pads (max 0.0 (- 5.0 conf-b))
       #:confirmed-enemy-gases conf-g
       #:seen-primary-prod prim-p #:seen-tech-prod tech-p
       #:seen-tech-tier tier #:seen-enemy-upgrades upgs
       #:visible-enemy-army-val-weighted vis-w
       #:fog-retained-army-val-weighted ret-w
       #:dt-since-enemy-main-or-nat-seen 45.0
       #:dt-since-enemy-combat-seen 20.0
       #:physics-unaccounted-weighted unacc-w
       #:early-aggro-signal aggro))
    (define z
      (evaluate-owm-state-raw-logits-with-weights
       f
       (owm-net-weights-w-skip trained-wts)
       (owm-net-weights-b-out trained-wts)
       (owm-net-weights-w1 trained-wts)
       (owm-net-weights-b1 trained-wts)
       (owm-net-weights-w2 trained-wts)
       (owm-net-weights-b2 trained-wts)
       (owm-net-weights-w3 trained-wts)))
    (define pr
      (decode-owm-state-logits
       z
       #:visible-army-val-weighted vis-w
       #:visible-army-val-unweighted vis-unw
       #:confirmed-bases conf-b
       #:confirmed-gases conf-g
       #:seen-prod-count (+ prim-p tech-p)
       #:scouted-enemy-main? #t
       #:seen-upgrades upgs))
    (define cs (owm-state-prediction-clade-shares pr))
    (hasheq 'label label
            'elapsed_sec sec
            'army_p50 (round-n (owm-state-prediction-army-val-p50 pr) 1)
            'army_p80 (round-n (owm-state-prediction-army-val-p80 pr) 1)
            'workers (round-n (owm-state-prediction-workers pr) 1)
            'bases (round-n (owm-state-prediction-bases pr) 2)
            'gases (round-n (owm-state-prediction-gases pr) 2)
            'upgrades (round-n (owm-state-prediction-upgrades pr) 2)
            'clade_shares
            (hasheq 'bio_light (round-n (hash-ref cs 'bio-light 0.0) 3)
                    'armored_mech_robo (round-n (hash-ref cs 'armored-mech-robo 0.0) 3)
                    'splash_siege (round-n (hash-ref cs 'splash-siege 0.0) 3)
                    'flyer_harass (round-n (hash-ref cs 'flyer-harass 0.0) 3)
                    'capital_air (round-n (hash-ref cs 'capital-air 0.0) 3))))

  (define extreme-comp-audits
    (list
     (eval-extreme-comp-probe "mass_queens_zvz_9m" 'Zerg 'Zerg 540.0 62.0 4.0 3400.0 4.0 1.0 1.0 0.0 0.0 1.0 450.0 450.0 900.0 3200.0 0.0)
     (eval-extreme-comp-probe "mass_reapers_zvt_4m30s" 'Zerg 'Terran 270.0 34.0 2.0 900.0 1.0 2.0 3.0 0.0 0.0 0.0 375.0 300.0 750.0 950.0 0.89)
     (eval-extreme-comp-probe "early_stargate_voidrays_zvp_5m15s" 'Zerg 'Protoss 315.0 42.0 3.0 1100.0 2.0 3.0 1.0 2.0 0.5 0.0 475.0 400.0 950.0 1650.0 0.45)
     (eval-extreme-comp-probe "late_tempests_pvp_14m" 'Protoss 'Protoss 840.0 72.0 4.0 7200.0 4.0 8.0 4.0 3.0 1.0 3.0 900.0 750.0 2400.0 6200.0 0.0)
     (eval-extreme-comp-probe "sieged_tank_line_zvt_11m" 'Zerg 'Terran 660.0 70.0 4.0 5400.0 3.0 6.0 3.0 3.0 0.5 2.0 825.0 700.0 2200.0 4500.0 0.0)
     (eval-extreme-comp-probe "1base_6rax_marine_flood_pvt_7m" 'Protoss 'Terran 420.0 44.0 2.0 1350.0 1.0 1.0 6.0 1.0 0.5 0.0 2500.0 2500.0 2700.0 600.0 0.65)
     (eval-extreme-comp-probe "1starport_techlab_0air_tvt_9m_5183738" 'Terran 'Terran 540.0 63.0 3.0 3200.0 1.0 2.0 4.0 3.0 0.5 4.0 1050.0 1000.0 2450.0 1100.0 0.0)
     (eval-extreme-comp-probe "roach_hydra_lair_pvz_6m_5184704_cb2" 'Protoss 'Zerg 360.0 48.0 2.0 1400.0 2.0 1.0 1.0 2.0 0.5 2.0 1600.0 1400.0 1800.0 2200.0 0.0)
     (eval-extreme-comp-probe "roach_hydra_lair_pvz_6m_5184704_cb1" 'Protoss 'Zerg 360.0 48.0 2.0 1400.0 1.0 1.0 1.0 2.0 0.5 2.0 1600.0 1400.0 1800.0 2200.0 0.0)))

  (define live-owm-audits
    (list
     (eval-live-owm-state "5176680_live_owm_f10752" 'Zerg 'Terran 10752 69 5 3200.0 1 1 3 2 0.0 1746 5012.5 5350.0)
     (eval-live-owm-state "5176681_live_owm_f10192" 'Protoss 'Terran 10192 56 3 3400.0 1 1 3 2 180.0 1624 5087.5 5787.5)
     (eval-live-owm-state "5176681_live_owm_f10752" 'Protoss 'Terran 10752 59 4 3800.0 2 1 2 2 160.0 746 5387.5 6100.0)
     (eval-live-owm-state "5176681_live_owm_f10780" 'Protoss 'Terran 10780 59 4 3800.0 2 1 2 2 155.0 746 5525.0 6237.5)))

  (define full-report
    (hasheq
     'architecture "32 -> 48 -> 32 -> 12 GELU MLP + Linear Skip"
     'dataset
     (hasheq 'pro_corpus_games pro-games-ok
             'ladder_arena_games ladder-games-ok
             'total_games (+ pro-games-ok ladder-games-ok)
             'total_trajectories (* 2 (+ pro-games-ok ladder-games-ok))
             'train_games (set-count train-games)
             'val_games (set-count val-games)
             'train_val_game_overlap overlap-cnt
             'train_windows (length train-samples)
             'val_windows (length val-samples)
             'parse_sec t-parse
             'train_sec t-train)
     'held_out_val_all
     (hasheq 'legacy_baseline base-val-all
             'pre_retrain_net pre-val-all
             'owm_state_net net-val-all)
     'held_out_val_pro_corpus
     (hasheq 'legacy_baseline base-val-pro
             'pre_retrain_net pre-val-pro
             'owm_state_net net-val-pro)
     'held_out_val_ladder_arena
     (hasheq 'legacy_baseline base-val-lad
             'pre_retrain_net pre-val-lad
             'owm_state_net net-val-lad)
     'train_fit_summary net-train-all
     'extreme_composition_probes extreme-comp-audits
     'replay_audits
     (hasheq 'match_5176680 audit-680
             'match_5176681 audit-681
             'live_scbot_owm_states live-owm-audits)))

  (call-with-output-file eval-json-out
    #:exists 'replace
    (lambda (out) (write-json full-report out #:indent 2)))
  (printf "[w31-owm] Wrote evaluation report to ~a\n" eval-json-out)

  (printf "\n=== HELD-OUT VALIDATION SUMMARY (ALL: ~a windows across ~a disjoint games) ===\n"
          (length val-samples) (set-count val-games))
  (printf "  Legacy Baseline : army_MAE=~a | med_rel=~a | lp_RMSE=~a | p80_cov=~a | wk_MAE=~a | base_MAE=~a | gas_MAE=~a | upg_MAE=~a | clade_KL=~a\n"
          (hash-ref base-val-all 'army_p50_mae)
          (hash-ref base-val-all 'army_p50_median_rel_err)
          (hash-ref base-val-all 'army_log_parity_rmse)
          (hash-ref base-val-all 'army_p80_coverage)
          (hash-ref base-val-all 'worker_mae)
          (hash-ref base-val-all 'base_mae)
          (hash-ref base-val-all 'gas_mae)
          (hash-ref base-val-all 'upgrade_mae)
          (hash-ref base-val-all 'clade_kl_div))
  (printf "  Pre-Retrain W33 : army_MAE=~a | med_rel=~a | lp_RMSE=~a | p80_cov=~a | wk_MAE=~a | base_MAE=~a | gas_MAE=~a | upg_MAE=~a | clade_KL=~a\n"
          (hash-ref pre-val-all 'army_p50_mae)
          (hash-ref pre-val-all 'army_p50_median_rel_err)
          (hash-ref pre-val-all 'army_log_parity_rmse)
          (hash-ref pre-val-all 'army_p80_coverage)
          (hash-ref pre-val-all 'worker_mae)
          (hash-ref pre-val-all 'base_mae)
          (hash-ref pre-val-all 'gas_mae)
          (hash-ref pre-val-all 'upgrade_mae)
          (hash-ref pre-val-all 'clade_kl_div))
  (printf "  OWM-State-Net   : army_MAE=~a | med_rel=~a | lp_RMSE=~a | p80_cov=~a | wk_MAE=~a | base_MAE=~a | gas_MAE=~a | upg_MAE=~a | clade_KL=~a\n"
          (hash-ref net-val-all 'army_p50_mae)
          (hash-ref net-val-all 'army_p50_median_rel_err)
          (hash-ref net-val-all 'army_log_parity_rmse)
          (hash-ref net-val-all 'army_p80_coverage)
          (hash-ref net-val-all 'worker_mae)
          (hash-ref net-val-all 'base_mae)
          (hash-ref net-val-all 'gas_mae)
          (hash-ref net-val-all 'upgrade_mae)
          (hash-ref net-val-all 'clade_kl_div))
  (define bfog (hash-ref base-val-all 'pre_contact_fog_360_540))
  (define nfog (hash-ref net-val-all 'pre_contact_fog_360_540))
  (printf "=== PRE-CONTACT FOG SLICE (360s..540s, vis < 400, n=~a) ===\n" (hash-ref nfog 'n_samples))
  (printf "  Legacy Baseline : army_MAE=~a | med_rel=~a | lp_RMSE=~a | p80_cov=~a\n"
          (hash-ref bfog 'army_p50_mae)
          (hash-ref bfog 'army_p50_median_rel_err)
          (hash-ref bfog 'army_log_parity_rmse)
          (hash-ref bfog 'army_p80_coverage))
  (printf "  OWM-State-Net   : army_MAE=~a | med_rel=~a | lp_RMSE=~a | p80_cov=~a\n"
          (hash-ref nfog 'army_p50_mae)
          (hash-ref nfog 'army_p50_median_rel_err)
          (hash-ref nfog 'army_log_parity_rmse)
          (hash-ref nfog 'army_p80_coverage))

  (printf "\n=== #5176680 & #5176681 HELD-OUT AUDIT ===\n")
  (for ([ck (in-list (append audit-680 audit-681))])
    (define gt (hash-ref ck 'ground_truth))
    (define np (hash-ref ck 'owm_state_net_pred))
    (define lp (hash-ref ck 'legacy_envelope_pred))
    (printf "  ~a f=~a (~as): true_alive=~a (with_ip=~a, w=~a, b=~a, g=~a) | old_live=~a | legacy_p50=~a | NET_p50=~a NET_p80=~a (w=~a, b=~a, g=~a)\n"
            (hash-ref ck 'game_id)
            (hash-ref ck 'frame)
            (hash-ref ck 'elapsed_sec)
            (hash-ref gt 'army_val_alive_weighted)
            (hash-ref gt 'army_val_with_in_progress_weighted)
            (hash-ref gt 'workers)
            (hash-ref gt 'bases)
            (hash-ref gt 'gases)
            (hash-ref ck 'old_owm_live_logged_army)
            (hash-ref lp 'army_val_p50)
            (hash-ref np 'army_val_p50)
            (hash-ref np 'army_val_p80)
            (hash-ref np 'workers)
            (hash-ref np 'bases)
            (hash-ref np 'gases)))
  (printf "\n=== #5176680 & #5176681 LIVE [SCBOT_OWM] FEATURE EVAL ===\n")
  (for ([la (in-list live-owm-audits)])
    (printf "  ~a (f=~a, ~as): true_alive=~a (with_ip=~a) | old_owm=~a | NET_p50=~a NET_p80=~a (unw50=~a, w=~a, b=~a, g=~a)\n"
            (hash-ref la 'label)
            (hash-ref la 'frame)
            (hash-ref la 'elapsed_sec)
            (hash-ref la 'true_alive_army_weighted)
            (hash-ref la 'true_with_in_progress_weighted)
            (hash-ref la 'old_owm_live_logged_army)
            (hash-ref la 'owm_state_net_p50)
            (hash-ref la 'owm_state_net_p80)
            (hash-ref la 'owm_state_net_unweighted_p50)
            (hash-ref la 'owm_state_net_workers)
            (hash-ref la 'owm_state_net_bases)
            (hash-ref la 'owm_state_net_gases))))
