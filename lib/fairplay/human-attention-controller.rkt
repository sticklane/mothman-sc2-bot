#lang racket/base

;; =============================================================================
;; Layer 4.5 Single Authoritative Human Fair-Play & Attention Controller
;; (`lib/fairplay/human-attention-controller.rkt`)
;;
;; Single chokepoint between Layer 2 (`lib/macro/` + `worker-saturation-policy.rkt`)
;; and Layer 3-4 (`lib/tactics/`) above, and thin wire serialization below.
;; Zero imports of `lib/bot-runtime.rkt` or `lib/sc2-protobuf-ws.rkt`.
;; =============================================================================

(require racket/flonum
         racket/list
         racket/math
         racket/set
         "fairplay-types.rkt"
         "camera-scheduler.rkt"
         "selection-batcher.rkt"
         "../sc2-game-constants.rkt"
         "../sc2-typed-commands.rkt"
         "../perception/frame-perception.rkt"
         "../macro/macro-types.rkt"
         "../macro/expansion-cancel.rkt"
         "../plan/worker-saturation-policy.rkt"
         "../tactics/tactics-types.rkt")

(provide (all-from-out "fairplay-types.rkt")
         build-preview-bid
         current-attention-observer
         attention-controller?
         make-human-attention-controller
         reset-human-attention-controller!
         attention-controller-profile
         attention-controller-feedback
         attention-controller-telemetry
         attention-controller-bind-control-group!
         attention-controller-egg-hotkey-bind!
         zerg-egg-target-cg-for-unit-sym
         SQUAD-CG-SLOTS
         DEFAULT-SQUAD-CG-MAP
         BOUND-CG-TACTICAL-HOTKEY-NONE-IDS
         GLOBAL-HOTKEY-NONE-IDS
         NON-STRAGGLER-UNIT-SYMS
         NON-STRAGGLER-RALLY-GROUPS
         NOVA-BALL-STEER-DEDUP-DIST-TILES
         NOVA-BALL-STEER-MIN-GAP-LOOPS
         NOVA-BALL-HOLD-MAX-LOOPS
         NOVA-BALL-CRISIS-MIN-SALIENCE
         classify-ability-locality
         resolve-symbol-ability-id
         macro-order->intent-cmds
         cancel-build-intent
         expansion-alerts->intents+bids
         sat-cmd->intent-cmd
         tactical-batch->intent-cmd
         squad-click-sent?
         salience-req->camera-bid
         attention-feedback->tactical-budget
         enemy-base-mineral-drill-exploit?
         step-human-attention-controller!
         fairplay-step-result-emitted-cmd-sigs
         emitted-cmd-sig-present?
         emitted-cmd-sig-point-near?
         fairplay-step-result->typed-wire-actions
         UNBOUND-MACRO-SYNC-SALIENCE
         UNBOUND-PRODUCER-SYNC-SALIENCE)

(define ENEMY-TH-DRILL-BAN-RADIUS 19.0) ; physics: forbid 3666/298 gather within 19.0t of visible enemy TH
(define OWN-READY-TH-SAFE-GATHER-RADIUS 14.0) ; physics: allow mining within 14.0t of own completed landed TH
(define UNBOUND-MACRO-SYNC-SALIENCE 0.72) ; governor-param: salience for unbound TownHall/unit bind glance
(define UNBOUND-PRODUCER-SYNC-SALIENCE 0.89) ; governor-param: elevated salience when completed producer/tech structure is unbound
(define UNBOUND-MACRO-SYNC-MIN-DWELL-LOOPS 8) ; pro-data: 8f (0.36s) bind glance request dwell (4f fixation + 4f exit)
(define UNBOUND-SYNC-CLUSTER-RADIUS-TILES 10.0) ; physics: <=10.0t co-screen cluster radius around centroid inside 24x18 viewport
(define PER-BASE-MACRO-ABILITY-SALIENCE 0.84) ; governor-param: P1 per-base Inject/MULE/Chrono/Rally glance salience
(define PER-BASE-MACRO-ABILITY-DWELL-LOOPS 8) ; pro-data: 8f (0.36s) fast per-base macro ability glance min-dwell
(define MAX-COALESCED-SAT-BATCHES-PER-VISIT 2) ; pro-data: <=2 coalesced box-click saturation batches per base visit (mineral + gas)

;; =============================================================================
;; 1. Canonical Symbol -> SC2 Ability ID Resolution (L0/L1 Parity)
;; =============================================================================

(define BUILD-ABILITY-BY-SYM
  (make-immutable-hasheq
   '((hatchery . 1152) (spawning-pool . 1155) (evolution-chamber . 1156)
     (hydralisk-den . 1157) (spire . 1158) (ultralisk-cavern . 1159)
     (infestation-pit . 1160) (nydus-network . 1161) (baneling-nest . 1162)
     (lurker-den . 1163) (lurker-den-mp . 1163) (roach-warren . 1165)
     (spine-crawler . 1166) (spore-crawler . 1167) (nydus-worm . 1768)
     (extractor . 1154)
     (command-center . 318) (supply-depot . 319) (refinery . 320)
     (barracks . 321) (engineering-bay . 322) (missile-turret . 323)
     (bunker . 324) (sensor-tower . 326) (ghost-academy . 327)
     (factory . 328) (starport . 329) (armory . 331) (fusion-core . 333)
     (nexus . 880) (pylon . 881) (assimilator . 882) (gateway . 883)
     (forge . 884) (fleet-beacon . 885) (twilight-council . 886)
     (photon-cannon . 887) (stargate . 889) (templar-archive . 890)
     (templar-archives . 890) (dark-shrine . 891) (robotics-bay . 892)
     (robotics-support-bay . 892) (robotics-facility . 893)
     (cybernetics-core . 894) (shield-battery . 895))))

(define ADDON-ABILITY-BY-SYM
  (make-immutable-hasheq
   '((tech-lab . 3682) (techlab . 3682) (reactor . 3683)
     (barracks-tech-lab . 421) (barracks-techlab . 421) (barracks-reactor . 422)
     (factory-tech-lab . 454) (factory-techlab . 454) (factory-reactor . 455)
     (starport-tech-lab . 487) (starport-techlab . 487) (starport-reactor . 488))))

(define TRAIN-ABILITY-BY-SYM
  (make-immutable-hasheq
   '((drone . 1342) (zergling . 1343) (overlord . 1344) (hydralisk . 1345)
     (mutalisk . 1346) (ultralisk . 1348) (roach . 1351) (infestor . 1352)
     (corruptor . 1353) (viper . 1354) (swarm-host . 1356) (swarmhost . 1356)
     (queen . 1632) (baneling . 4121) (ravager . 2330) (lurker . 2332)
     (brood-lord . 1372) (broodlord . 1372) (overseer . 1448)
     (scv . 524) (marine . 560) (reaper . 561) (ghost . 562) (marauder . 563)
     (siege-tank . 591) (thor . 594) (hellion . 595) (hellbat . 596)
     (cyclone . 597) (widow-mine . 614) (medivac . 620) (banshee . 621)
     (raven . 622) (battlecruiser . 623) (viking . 624) (viking-fighter . 624)
     (liberator . 626)
     (probe . 1006) (zealot . 916) (stalker . 917) (high-templar . 919)
     (dark-templar . 920) (sentry . 921) (adept . 922)
     (warp-prism . 976) (observer . 977) (colossus . 978) (immortal . 979)
     (disruptor . 994) (phoenix . 946) (carrier . 948) (void-ray . 950)
     (voidray . 950) (oracle . 954) (tempest . 955) (mothership . 110))))

(define WARP-IN-ABILITY-BY-SYM
  (make-immutable-hasheq
   '((zealot . 1413) (warp-in-zealot . 1413)
     (stalker . 1414) (warp-in-stalker . 1414)
     (high-templar . 1416) (warp-in-high-templar . 1416)
     (dark-templar . 1417) (warp-in-dark-templar . 1417)
     (sentry . 1418) (warp-in-sentry . 1418)
     (adept . 1419) (warp-in-adept . 1419))))

(define MORPH-ABILITY-BY-SYM
  (make-immutable-hasheq
   '((baneling . 4121) (morph-baneling . 4121)
     (ravager . 2330) (morph-ravager . 2330)
     (lurker . 2332) (lurker-mp . 2332) (morph-lurker . 2332)
     (brood-lord . 1372) (broodlord . 1372) (morph-brood-lord . 1372)
     (overseer . 1448) (morph-overseer . 1448)
     (overlord-transport . 2708) (dropperlord . 2708) (morph-overlord-transport . 2708)
     (archon . 1766) (morph-archon . 1766) (archon-warp . 1766)
     (lair . 1216) (morph-lair . 1216)
     (hive . 1218) (morph-hive . 1218)
     (greater-spire . 1220) (morph-greater-spire . 1220)
     (lurker-den . 2112) (lurker-den-mp . 2112)
     (morph-lurker-den . 2112) (morph-lurker-den-mp . 2112)
     (orbital-command . 1516) (morph-orbital-command . 1516)
     (planetary-fortress . 1450) (morph-planetary-fortress . 1450)
     (warp-gate . 1518) (warpgate . 1518) (morph-warpgate . 1518) (morph-warp-gate . 1518)
     (gateway . 1520) (morph-gateway . 1520)
     (siege-mode . 388) (morph-siege-mode . 388)
     (unsiege . 390) (unsiege-mode . 390) (morph-unsiege . 390) (unsiege-tank . 390)
     (hellbat . 1998) (morph-hellbat . 1998)
     (hellion . 1978) (morph-hellion . 1978)
     (viking-assault . 403) (morph-viking-assault . 403)
     (viking-fighter . 405) (morph-viking-fighter . 405)
     (liberator-ag . 2558) (morph-liberator-ag . 2558)
     (liberator-aa . 2560) (morph-liberator-aa . 2560) (morph-liberator-aa-mode . 2560) (morph-liberatoraamode . 2560)
     (thor-high-impact . 2362) (morph-thor-high-impact . 2362)
     (thor-explosive . 2364) (morph-thor-explosive . 2364)
     (supply-depot-lower . 556) (morph-supply-depot-lower . 556)
     (supply-depot-raise . 558) (morph-supply-depot-raise . 558)
     (warp-prism-phasing . 1528) (morph-warp-prism-phasing . 1528) (morph-warpprismphasing . 1528)
     (warp-prism-transport . 1530) (morph-warp-prism-transport . 1530) (morph-warpprismtransport . 1530)
     (observer-mode . 3739) (morph-observer-mode . 3739)
     (observer-siege-mode . 3741) (morph-observer-siege-mode . 3741)
     (oversight-mode . 3743) (morph-oversight-mode . 3743)
     (overseer-mode . 3745) (morph-overseer-mode . 3745)
     (burrow . 3661) (burrow-down . 3661)
     (widow-mine-burrow . 2095) (burrow-widow-mine . 2095)
     (lurker-burrow . 2108) (burrow-lurker . 2108)
     (unburrow . 3662) (burrow-up . 3662)
     (widow-mine-unburrow . 2097) (unburrow-widow-mine . 2097) (burrow-up-widow-mine . 2097)
     (lurker-unburrow . 2110) (unburrow-lurker . 2110) (burrow-up-lurker . 2110)
     (spine-crawler-uproot . 1725) (spore-crawler-uproot . 1727) (uproot . 3681)
     (spine-crawler-root . 1729) (spore-crawler-root . 1731) (root . 3680)
     (lift . 3679) (land . 3678))))

;; Static offline-safe research ability table covering all 85 SC2-TECH-GRAPH
;; 'research nodes plus canonical aliases (used whenever SC2-LIVE-DATA-ACTIVE? is #f).
(define RESEARCH-ABILITY-BY-SYM
  (make-immutable-hasheq
   '(;; Zerg
     (zergling-movementspeed . 1253) (metabolic-boost . 1253)
     (zergling-attackspeed . 1252) (adrenal-glands . 1252)
     (glial-reconstitution . 216) (tunneling-claws . 217)
     (centrifugal-hooks . 1482) (centrifical-hooks . 1482)
     (grooved-spines . 1282) (muscular-augments . 1283)
     (hydralisk-frenzy . 1284) (frenzy . 1284)
     (adaptive-talons . 3709) (lurker-range . 3710) (seismic-spines . 3710)
     (chitinous-plating . 265) (anabolic-synthesis . 263)
     (burrow . 1225)
     (pneumatized-carapace . 1223) (overlord-speed . 1223) (overlordspeed . 1223)
     (neural-parasite . 1455) (microbial-shroud . 1457) (amorphous-armorcloud . 1457)
     (zerg-melee-weapons-1 . 1186) (melee-attacks-1 . 1186)
     (zerg-melee-weapons-2 . 1187) (melee-attacks-2 . 1187)
     (zerg-melee-weapons-3 . 1188) (melee-attacks-3 . 1188)
     (zerg-missile-weapons-1 . 1192) (missile-attacks-1 . 1192)
     (zerg-missile-weapons-2 . 1193) (missile-attacks-2 . 1193)
     (zerg-missile-weapons-3 . 1194) (missile-attacks-3 . 1194)
     (zerg-ground-armor-1 . 1189) (ground-carapace-1 . 1189) (zerg-ground-carapace-1 . 1189)
     (zerg-ground-armor-2 . 1190) (ground-carapace-2 . 1190) (zerg-ground-carapace-2 . 1190)
     (zerg-ground-armor-3 . 1191) (ground-carapace-3 . 1191) (zerg-ground-carapace-3 . 1191)
     (zerg-flyer-weapons-1 . 1312) (flyer-attacks-1 . 1312)
     (zerg-flyer-weapons-2 . 1313) (flyer-attacks-2 . 1313)
     (zerg-flyer-weapons-3 . 1314) (flyer-attacks-3 . 1314)
     (zerg-flyer-armor-1 . 1315) (flyer-carapace-1 . 1315)
     (zerg-flyer-armor-2 . 1316) (flyer-carapace-2 . 1316)
     (zerg-flyer-armor-3 . 1317) (flyer-carapace-3 . 1317)
     ;; Terran
     (stimpack . 730) (combat-shield . 731) (combat-shields . 731) (shield-wall . 731)
     (concussive-shells . 732) (punisher-grenades . 732)
     (infernal-preigniter . 761) (infernal-pre-igniter . 761)
     (drilling-claws . 764) (lock-on-range . 765) (smart-servos . 766)
     (cyclone-lock-on-damage . 769) (mag-field-accelerator . 769)
     (hurricane-thrusters . 770)
     (hi-sec-auto-tracking . 650) (hisec-auto-tracking . 650)
     (terran-building-armor . 651) (neosteel-armor . 651) (neosteel-frame . 655)
     (banshee-cloak . 790) (cloaking-field . 790) (corvid-reactor . 793)
     (hyperflight-rotors . 799) (interference-matrix . 807)
     (advanced-ballistics . 1533)
     (caduceus-reactor . 1535) (medivac-caduceus-reactor . 1535)
     (personal-cloaking . 820) (weapon-refit . 1532)
     (terran-infantry-weapons-1 . 652) (infantry-weapons-1 . 652)
     (terran-infantry-weapons-2 . 653) (infantry-weapons-2 . 653)
     (terran-infantry-weapons-3 . 654) (infantry-weapons-3 . 654)
     (terran-infantry-armor-1 . 656) (infantry-armor-1 . 656)
     (terran-infantry-armor-2 . 657) (infantry-armor-2 . 657)
     (terran-infantry-armor-3 . 658) (infantry-armor-3 . 658)
     (terran-vehicle-weapons-1 . 855) (vehicle-weapons-1 . 855)
     (terran-vehicle-weapons-2 . 856) (vehicle-weapons-2 . 856)
     (terran-vehicle-weapons-3 . 857) (vehicle-weapons-3 . 857)
     (terran-vehicle-plating-1 . 864) (terran-vehicle-and-ship-plating-1 . 864) (vehicle-and-ship-plating-1 . 864)
     (terran-vehicle-plating-2 . 865) (terran-vehicle-and-ship-plating-2 . 865) (vehicle-and-ship-plating-2 . 865)
     (terran-vehicle-plating-3 . 866) (terran-vehicle-and-ship-plating-3 . 866) (vehicle-and-ship-plating-3 . 866)
     (terran-ship-weapons-1 . 861) (ship-weapons-1 . 861)
     (terran-ship-weapons-2 . 862) (ship-weapons-2 . 862)
     (terran-ship-weapons-3 . 863) (ship-weapons-3 . 863)
     ;; Protoss
     (warpgate . 1568) (warp-gate . 1568) (warp-gate-research . 1568) (warpgate-research . 1568)
     (hallucination . 1571)
     (charge . 1592) (blink . 1593) (blink-tech . 1593)
     (resonating-glaives . 1594) (adept-piercing-attack . 1594)
     (psi-storm . 1126) (psionic-storm . 1126) (psistorm . 1126) (psi-storm-tech . 1126) (psistorm-tech . 1126)
     (shadow-strike . 2720) (shadow-stride . 2720)
     (extended-thermal-lance . 1097)
     (gravitic-booster . 1093) (gravitic-boosters . 1093)
     (gravitic-drive . 1094)
     (anion-pulse-crystals . 46) (flux-vanes . 48) (tectonic-destabilizers . 49)
     (protoss-ground-weapons-1 . 1062) (ground-weapons-1 . 1062)
     (protoss-ground-weapons-2 . 1063) (ground-weapons-2 . 1063)
     (protoss-ground-weapons-3 . 1064) (ground-weapons-3 . 1064)
     (protoss-ground-armor-1 . 1065) (ground-armor-1 . 1065)
     (protoss-ground-armor-2 . 1066) (ground-armor-2 . 1066)
     (protoss-ground-armor-3 . 1067) (ground-armor-3 . 1067)
     (protoss-shields-1 . 1068) (shields-1 . 1068)
     (protoss-shields-2 . 1069) (shields-2 . 1069)
     (protoss-shields-3 . 1070) (shields-3 . 1070)
     (protoss-air-weapons-1 . 1562) (air-weapons-1 . 1562)
     (protoss-air-weapons-2 . 1563) (air-weapons-2 . 1563)
     (protoss-air-weapons-3 . 1564) (air-weapons-3 . 1564)
     (protoss-air-armor-1 . 1565) (air-armor-1 . 1565)
     (protoss-air-armor-2 . 1566) (air-armor-2 . 1566)
     (protoss-air-armor-3 . 1567) (air-armor-3 . 1567))))

(define (lookup-live-research-ability-id sym)
  (or (sc2-upgrade-research-ability-id sym)
      (let ([s (symbol->string sym)])
        (and (> (string-length s) 9) ; physics: strip "research-" prefix alias
             (string=? (substring s 0 9) "research-") ; physics: prefix slice 0..9
             (sc2-upgrade-research-ability-id (string->symbol (substring s 9))))))) ; physics: suffix after prefix 9

(define (lookup-static-research-ability-id sym)
  (or (hash-ref RESEARCH-ABILITY-BY-SYM sym #f)
      (let ([s (symbol->string sym)])
        (and (> (string-length s) 9) ; physics: strip "research-" prefix alias
             (string=? (substring s 0 9) "research-")
             (hash-ref RESEARCH-ABILITY-BY-SYM (string->symbol (substring s 9)) #f)))))

(define SPELL-OR-ABILITY-BY-SYM
  (make-immutable-hasheq
   '((move . 16) (patrol . 17) (hold-position . 18) (stop . 3665)
     (attack . 23) (attack-unit . 23)
     (harvest-gather . 3666) (rally-workers . 3690) (rally-units . 3673)
     (cancel-build . 314) (salvage . 32) (baneling-explode . 42)
     (bunker-unload . 408) (nydus-unload . 1438) (nydus-worm-unload . 2371)
     (stim . 3675) (stimpack . 3675) (stim-marine . 380) (stim-marauder . 253)
     (guardian-shield . 76) (cloak-banshee . 392) (decloak-banshee . 393)
     (cloak-ghost . 382) (decloak-ghost . 383)
     (hallucination-archon . 146) (hallucination-colossus . 148)
     (hallucination-high-templar . 150) (hallucination-immortal . 152)
     (hallucination-phoenix . 154) (hallucination-probe . 156)
     (hallucination-stalker . 158) (hallucination-void-ray . 160)
     (hallucination-warp-prism . 162) (hallucination-zealot . 164)
     (hallucination-oracle . 2114) (hallucination-disruptor . 2389)
     (hallucination-adept . 2391)
     (medivac-boost . 2116) (ignite-afterburners . 2116)
     (immortal-barrier . 2328) (prismatic-alignment . 2393)
     (pulsar-beam . 2375) (pulsar-beam-on . 2375) (pulsar-beam-off . 2376)
     (build-interceptors . 1042) (hydralisk-frenzy . 4109)
     (spawn-changeling . 181) (overlord-generate-creep . 1692)
     (cancel-adept-phase-shift . 2594) (cancel-phase-shift . 2594) (cancel-adept-shade . 2596)
     (emp-round . 1628) (emp . 1628) (psi-storm . 1036) (psistorm . 1036)
     (force-field . 1526) (forcefield . 1526)
     (blink . 3687) (blink-stalker . 1442) (shadow-stride . 2700)
     (adept-phase-shift . 2544) (purification-nova . 2346)
     (oracle-revelation . 2146) (revelation . 2146) (stasis-ward . 2505)
     (time-warp . 2244) (mass-recall . 3757) (nexus-mass-recall . 3757) (strategic-recall . 3757)
     (mothership-mass-recall . 142)
     (fungal-growth . 74) (microbial-shroud . 4111) (corrosive-bile . 2338)
     (blinding-cloud . 2063) (spawn-locusts . 2704) (locust-swoop . 2387)
     (spawn-creep-tumor . 1694) (spread-creep-tumor . 1733) (build-creep-tumor . 3691)
     (spine-crawler-uproot . 1725) (spine-crawler-root . 1729)
     (spore-crawler-uproot . 1727) (spore-crawler-root . 1731)
     (scanner-sweep . 399) (scan . 399) (tactical-jump . 2358)
     (kd8-charge . 2588) (auto-turret . 1764) (nuke-calldown . 1622)
     (unload-all-at . 3669) (medivac-unload-all-at . 396)
     (warp-prism-unload-all-at . 913) (overlord-unload-all-at . 1408)
     (inject-larva . 251) (transfusion . 1664) (transfuse . 1664)
     (neural-parasite . 249) (abduct . 2067) (parasitic-bomb . 2542)
     (viper-consume . 2073) (consume . 2073) (viper-consume-structure . 2073)
     (contaminate . 1825) (caustic-spray . 2324)
     (calldown-mule . 171) (mule-drop . 171)
     (supply-drop . 255) (calldown-extra-supplies . 255) (extra-supplies . 255)
     (heal . 386) (repair . 3685) (effect-repair . 3685)
     (load . 3668) (bunker-load . 407) (nydus-load . 1437) (nydus-worm-load . 2370)
     (steady-targeting . 2714) (snipe . 2714) (yamato-cannon . 401) (yamato . 401)
     (interference-matrix . 3747) (anti-armor-missile . 3753) (lock-on . 2350)
     (widow-mine-attack . 2099) (widow-mine-retarget . 2099)
     (chrono-boost . 3755) (chronoboost . 3755) (chrono-boost-legacy . 261)
     (battery-overcharge . 4107)
     (energy-recharge . 4126) (nexus-energy-recharge . 4126)
     (shield-battery-recharge . 4113) (shield-battery-restore . 4113)
     (effect-restore . 3765) (shield-battery-restore-410 . 3765) (restore-shields . 1980)
     (feedback . 140) (graviton-beam . 173) (charge . 1819)
     (mothership-mass-recall-legacy . 2368)
     (smart . 1) (hold-position-general . 3793)))) ; physics: SC2 core Smart/HoldPositionGeneral ability IDs

(define (resolve-symbol-ability-id kind sym)
  (case kind
    [(train train-batch)
     (or (hash-ref TRAIN-ABILITY-BY-SYM sym #f)
         (hash-ref MORPH-ABILITY-BY-SYM sym #f))]
    [(warp-in warp-in-batch)
     (hash-ref WARP-IN-ABILITY-BY-SYM sym #f)]
    [(morph-unit-batch morph-bldg morph)
     (or (hash-ref MORPH-ABILITY-BY-SYM sym #f)
         (hash-ref TRAIN-ABILITY-BY-SYM sym #f))]
    [(build expand)
     (or (hash-ref BUILD-ABILITY-BY-SYM sym #f)
         (hash-ref ADDON-ABILITY-BY-SYM sym #f)
         (hash-ref MORPH-ABILITY-BY-SYM sym #f))]
    [(addon)
     (hash-ref ADDON-ABILITY-BY-SYM sym #f)]
    [(research)
     (or (lookup-live-research-ability-id sym)
         (lookup-static-research-ability-id sym))]
    [else
     (cond
       [(and (memq sym '(shield-battery-recharge shield-battery-restore))
             (not (sc2-ability-live-available? 4113))
             (sc2-ability-live-available? 3765))
        3765]
       [else
        (or (hash-ref SPELL-OR-ABILITY-BY-SYM sym #f)
            (hash-ref MORPH-ABILITY-BY-SYM sym #f)
            (let ([sp-id (sc2-spell-ability-id sym 0)])
              (and (> sp-id 0) sp-id))
            (lookup-live-research-ability-id sym)
            (lookup-static-research-ability-id sym)
            (hash-ref TRAIN-ABILITY-BY-SYM sym #f)
            (hash-ref BUILD-ABILITY-BY-SYM sym #f))])]))

;; =============================================================================
;; 2. Immutable Ability Locality Classifier (Enforced Across P0..P4)
;; =============================================================================

;; NoTarget bound-CG tactical mode/unroot/phase/shade/buff ability IDs routed via bound CG hotkeys
;; without triggering CG 4..8 macro structure bind glances.
(define BOUND-CG-TACTICAL-HOTKEY-NONE-IDS
  '(76 181 388 390 1528 1530 2095 2097 2108 2110 2362 2364 2560 2594 2596 3661 3662)) ; physics: GuardianShield/Changeling/Siege/Unsiege/PrismPhase/MineBurrow/LurkerBurrow/ThorModes/ShadeCancel/ZergBurrow

;; Global hotkey NoTarget ability IDs: production, larva/bldg morphs, research,
;; in-place addons, bound-CG mode/siege/burrow/unroot/phase hotkeys, and cancel/stop/hold.
(define GLOBAL-HOTKEY-NONE-IDS
  (list->seteqv
   '(;; Stop / Hold / Cancel
     4 18 314 3665 3793
     ;; Zerg Train & Larva/Structure/Cocoon Morphs (excludes Archon 1766 which is viewport)
     1342 1343 1344 1345 1346 1348 1351 1352 1353 1354 1356 1632
     80 4121 1156 1162 1216 1218 1220 1372 1448 2112 2330 2332 2708
     ;; Terran Train, Structure Morphs, In-Place Addons
     524 560 561 562 563 591 594 595 596 597 614 620 621 622 623 624 626
     1450 1516 421 422 454 455 487 488 3682 3683
     ;; Protoss Train & WarpGate/Gateway Morph + Interceptors
     110 916 917 919 920 921 922 946 948 950 954 955 976 977 978 979 994 1006
     1042 1518 1520
     ;; Self-cast squad buffs, shade cancel, bound-CG siege/burrow/unroot/phase/Thor modes, & Sentry hallucinations
     76 146 148 150 152 154 156 158 160 162 164 181 253 380 382 383 388 390 392 393
     1528 1530 1692 2095 2097 2108 2110 2114 2116 2328 2362 2364 2375 2376 2389 2391 2393 2560 2594 2596 3661 3662 3675 4109
     ;; Research abilities (Zerg, Terran, Protoss + generic 3692..3710)
     44 46 48 49 216 217 263 265
     650 651 652 653 654 655 656 657 658
     730 731 732 761 764 765 766 769 770 790 792 793 799 805 807 820
     855 856 857 861 862 863 864 865 866
     1062 1063 1064 1065 1066 1067 1068 1069 1070
     1093 1094 1097 1126
     1186 1187 1188 1189 1190 1191 1192 1193 1194
     1223 1225 1252 1253 1282 1283 1284
     1312 1313 1314 1315 1316 1317
     1455 1456 1457 1482 1532 1533 1535
     1562 1563 1564 1565 1566 1567 1568 1571 1592 1593 1594
     2297 2298 2299 2720
     3692 3693 3694 3695 3696 3697 3698 3699 3700 3701 3702 3703 3704 3705 3706
     3709 3710)))

(define MINIMAP-COARSE-POINT-IDS
  (list->seteqv
   '(16 17 19 23 3674 3690 3794 3795))) ; physics: Move/Patrol/Attack-Move/RallyWorkers TargetPoint minimap IDs

;; Maps `(ability-id, target-kind)` to its mandatory human locality class:
;;   - 'global-hotkey   : bound CG 4..8 NoTarget train/morph/research + bound CG NoTarget mode/buff hotkeys
;;   - 'minimap-coarse  : bound CG 0..4/6/7/9 coarse Move/Patrol/Attack-Move & TownHall RallyWorkers 3690 (TargetPoint ONLY!)
;;   - 'viewport-screen : ALL builds, Warp-Ins, Inject/MULE/Chrono, Orbital Scan 399 (raw_abil=4448),
;;                        RallyUnits 3673, unit-targeted RallyWorkers 3690, Gather 3666,
;;                        target_unit_tag focus-fire/spells, AoE spells, Depot/Uproot/Viking/Hellbat, Archon 1766!
(define (classify-ability-locality ability-id target-kind)
  (cond
    ;; Archon morph (1766) requires on-screen Templar pairing
    [(= ability-id 1766) 'viewport-screen]
    ;; Every unit-targeted command (focus-fire 23, Gather 3666, Gas build 320/882/1154,
    ;; Inject 251, MULE 171, Chrono 3755, Snipe, Yamato, Abduct, Repair) requires viewport!
    [(eq? target-kind 'unit) 'viewport-screen]
    ;; No-target commands in GLOBAL-HOTKEY-NONE-IDS use bound-CG global hotkeys; remaining
    ;; non-global mode switches (Viking/Hellbat/Depot/Uproot) require viewport!
    [(eq? target-kind 'none)
     (if (set-member? GLOBAL-HOTKEY-NONE-IDS ability-id)
         'global-hotkey
         'viewport-screen)]
    ;; Point-target Move/Patrol/Attack-Move can execute via coarse minimap click when off-screen
    [(and (eq? target-kind 'point)
          (set-member? MINIMAP-COARSE-POINT-IDS ability-id))
     'minimap-coarse]
    ;; All remaining point-target commands (builds, Warp-Ins, Scan 399, Rally, Blink, Storm, EMP, Bile, etc.)
    [else 'viewport-screen]))

;; =============================================================================
;; 3. Cross-Module Zero-Cycle Bridge Helpers (`lib/macro/` & `lib/tactics/`)
;; =============================================================================

(define (cancel-build-intent tag x y)
  (make-intent-cmd #:source 'macro-train #:priority 0
                   #:squad-or-group-id 'cg-macro-prod
                   #:unit-tags (list tag)
                   #:ability-id (hash-ref SC2-SPELL-ABILITY-IDS 'cancel-build)
                   #:target-x x #:target-y y))

;; Unfinished sites may be outside the bound production groups. Request
;; the camera so the normal selection and viewport checks can admit them.
(define (expansion-alerts->intents+bids alerts)
  (for/fold ([orders '()] [bids '()]) ([a (in-list alerts)])
    (define x (expansion-alert-x a))
    (define y (expansion-alert-y a))
    (values
     (if (expansion-alert-cancel? a)
         (cons (cancel-build-intent (expansion-alert-tag a) x y) orders)
         orders)
     (cons (make-camera-bid #:region-id 'base-defense #:focus-x x #:focus-y y
                            #:urgent-crisis? #t #:salience 1.0)
           bids))))

(define (tier->intent-priority tier)
  (case tier
    [(T0-survival) 0]
    [(T1-core) 1]
    [(T2-macro) 2]
    [(T3-scaling) 3]
    [else 2]))

;; Translates a `macro-order` (`lib/macro/macro-types.rkt`) plus resolved producer/builder
;; unit tags and optional placement/target coordinates into normalized `intent-cmd` structs.
(define (macro-order->intent-cmds ord resolved-tags
                                  #:second-slot? [second-slot? #f]
                                  #:target-xy [target-xy #f]
                                  #:target-unit-tag [target-unit-tag 0]
                                  #:warp-points [warp-points '()])
  (define clean-tags
    (filter (lambda (t) (and (exact-integer? t) (> t 0))) resolved-tags))
  (cond
    [(null? clean-tags) '()]
    [else
     (define kind (macro-order-kind ord))
     (define sym (macro-order-sym ord))
     (define prio (tier->intent-priority (macro-order-tier ord)))
     (define hint (or target-xy (macro-order-hint-xy ord)))
     (define tx (if (pair? hint) (exact->inexact (car hint)) 0.0))
     (define ty (if (pair? hint) (exact->inexact (cdr hint)) 0.0))
     (case kind
       [(warp-in-batch)
        (define wid (resolve-symbol-ability-id 'warp-in-batch sym))
        (cond
          [(not wid) '()]
          [(pair? warp-points)
           (for/list ([wg-tag (in-list clean-tags)]
                      [pt (in-list warp-points)])
             (make-intent-cmd #:source 'macro-warp
                              #:priority prio
                              #:squad-or-group-id 'base-warp
                              #:unit-tags (list wg-tag)
                              #:ability-id wid
                              #:target-kind 'point
                              #:target-x (car pt)
                              #:target-y (cdr pt)))]
          [else
           (list (make-intent-cmd #:source 'macro-warp
                                  #:priority prio
                                  #:squad-or-group-id 'base-warp
                                  #:unit-tags clean-tags
                                  #:ability-id wid
                                  #:target-kind 'point
                                  #:target-x tx
                                  #:target-y ty))])]
       [(build expand)
        (define bid (resolve-symbol-ability-id kind sym))
        (cond
          [(not bid) '()]
          ;; Gas structures (320 Refinery, 882 Assimilator, 1154 Extractor) target geyser UnitTag!
          [(memv bid '(320 882 1154))
           (if (> target-unit-tag 0)
               (list (make-intent-cmd #:source 'macro-build-gas
                                      #:priority prio
                                      #:squad-or-group-id 'base-build-gas
                                      #:unit-tags (list (car clean-tags))
                                      #:ability-id bid
                                      #:target-kind 'unit
                                      #:target-x tx
                                      #:target-y ty
                                      #:target-unit-tag target-unit-tag))
               '())]
          ;; Structure morphs routed through build (Lair/Hive/OC/PF/GreaterSpire/LurkerDen-morph)
          [(memv bid '(1216 1218 1220 1450 1516 2112))
           (list (make-intent-cmd #:source 'macro-morph-bldg
                                  #:priority prio
                                  #:squad-or-group-id 'cg-macro-th
                                  #:unit-tags clean-tags
                                  #:ability-id bid
                                  #:target-kind 'none
                                  #:target-x 0.0 ; physics: stationary NoTarget structure morph
                                  #:target-y 0.0))] ; physics: stationary NoTarget structure morph
          ;; Addons routed through build: require viewport fixation at `(bx, by)` when `target-xy` provided
          [(memv bid '(421 422 454 455 487 488 3682 3683))
           (if (pair? target-xy)
               (list (make-intent-cmd #:source 'macro-addon
                                      #:priority prio
                                      #:squad-or-group-id 'base-build
                                      #:unit-tags clean-tags
                                      #:ability-id bid
                                      #:target-kind 'point
                                      #:target-x (exact->inexact (car target-xy))
                                      #:target-y (exact->inexact (cdr target-xy))))
               (list (make-intent-cmd #:source 'macro-addon
                                      #:priority prio
                                      #:squad-or-group-id 'cg-macro-prod
                                      #:unit-tags clean-tags
                                      #:ability-id bid
                                      #:target-kind 'none
                                      #:target-x 0.0 ; physics: coordinate-less unit-test fallback
                                      #:target-y 0.0)))] ; physics: coordinate-less unit-test fallback
          [else
           (list (make-intent-cmd #:source 'macro-build
                                  #:priority prio
                                  #:squad-or-group-id (if (eq? kind 'expand) 'base-expand 'base-build)
                                  #:unit-tags (list (car clean-tags))
                                  #:ability-id bid
                                  #:target-kind 'point
                                  #:target-x tx
                                  #:target-y ty))])]
       [(addon)
        (define aid (resolve-symbol-ability-id 'addon sym))
        (cond
          [(not aid) '()]
          [(pair? target-xy)
           (list (make-intent-cmd #:source 'macro-addon
                                  #:priority prio
                                  #:squad-or-group-id 'base-build
                                  #:unit-tags clean-tags
                                  #:ability-id aid
                                  #:target-kind 'point
                                  #:target-x (exact->inexact (car target-xy))
                                  #:target-y (exact->inexact (cdr target-xy))))]
          [else
           (list (make-intent-cmd #:source 'macro-addon
                                  #:priority prio
                                  #:squad-or-group-id 'cg-macro-prod
                                  #:unit-tags clean-tags
                                  #:ability-id aid
                                  #:target-kind 'none
                                  #:target-x 0.0 ; physics: coordinate-less unit-test fallback
                                  #:target-y 0.0))])] ; physics: coordinate-less unit-test fallback
       [(swap-addon)
        (if target-xy
            (list (make-intent-cmd #:source 'macro-swap-addon
                                   #:priority prio
                                   #:squad-or-group-id 'base-build
                                   #:unit-tags (list (car clean-tags))
                                   #:ability-id 3678 ; physics: LAND ability for flying Terran facility
                                   #:target-kind 'point
                                   #:target-x tx
                                   #:target-y ty))
            '())]
       [(macro-ability)
        (define ab-id (resolve-symbol-ability-id 'macro-ability sym))
        (cond
          [(not ab-id) '()]
          [(> target-unit-tag 0)
           (list (make-intent-cmd #:source 'macro-ability
                                  #:priority prio
                                  #:squad-or-group-id 'base-macro
                                  #:unit-tags clean-tags
                                  #:ability-id ab-id
                                  #:target-kind 'unit
                                  #:target-x tx
                                  #:target-y ty
                                  #:target-unit-tag target-unit-tag))]
          [hint
           (list (make-intent-cmd #:source 'macro-ability
                                  #:priority prio
                                  #:squad-or-group-id (cond
                                                        [(= ab-id 3757) 'strategic-recall] ; physics: EFFECT_MASSRECALL_NEXUS
                                                        [(= ab-id 399) 'orbital-scan] ; physics: SCANNER_SWEEP
                                                        [else 'base-macro])
                                  #:unit-tags clean-tags
                                  #:ability-id ab-id
                                  #:target-kind 'point
                                  #:target-x tx
                                  #:target-y ty))]
          [else
           (list (make-intent-cmd #:source 'macro-ability
                                  #:priority prio
                                  #:squad-or-group-id 'cg-macro-th
                                  #:unit-tags clean-tags
                                  #:ability-id ab-id
                                  #:target-kind 'none))])]
       [else
        ;; 'train-batch, 'morph-unit-batch, 'morph-bldg, 'research
        (define ab-id (resolve-symbol-ability-id kind sym))
        (if ab-id
            (let ([cap-n (max 1 (macro-order-count ord))])
              (define use-tags
                (if (= ab-id 1766)
                    ;; Archon morph: 2 Templars per requested Archon
                    (take clean-tags (min (length clean-tags) (* 2 cap-n)))
                    (take clean-tags (min (length clean-tags) cap-n))))
              (define train? (eq? kind 'train-batch))
              (list (make-intent-cmd #:source (if train? 'train-batch 'macro-train)
                                     #:queue? (and train? second-slot?)
                                     #:priority prio
                                     #:squad-or-group-id 'cg-macro-prod
                                     #:unit-tags use-tags
                                     #:ability-id ab-id
                                     #:target-kind 'none
                                     #:target-x tx
                                     #:target-y ty)))
            '())])]))

(define (base-id->per-base-macro-id base-id)
  (cond
    [(not (symbol? base-id)) 'base-macro-1]
    [(eq? base-id 'base-main) 'base-macro-1]
    [(eq? base-id 'base-nat) 'base-macro-2]
    [else
     (define s (symbol->string base-id))
     (cond
       [(and (>= (string-length s) 11) ; governor-param: "base-macro-" prefix length
             (string=? (substring s 0 11) "base-macro-")) ; governor-param: per-base macro prefix
        base-id]
       [(and (> (string-length s) 5) ; governor-param: "base-" prefix length
             (string=? (substring s 0 5) "base-")) ; governor-param: per-base prefix
        (string->symbol (string-append "base-macro-" (substring s 5)))] ; governor-param: suffix after "base-"
       [else 'base-macro-1])]))

;; Maps `sat-directive` (`lib/plan/worker-saturation-policy.rkt`) into an `intent-cmd`
;; anchored at `(base-x, base-y)` (`'viewport-screen` unit-target by default, or `'minimap-coarse`
;; point-target for cross-base `RALLY_WORKERS` 3690 when `#:target-kind 'point`).
(define (sat-cmd->intent-cmd sc base-x base-y
                             #:base-id [base-id 'base-main]
                             #:target-kind [target-kind 'unit])
  (define tags
    (filter (lambda (t) (and (exact-integer? t) (> t 0))) ; physics: positive SC2 unit tags
            (sat-directive-unit-tags sc)))
  (define kind (sat-directive-kind sc))
  (define point-rally?
    (and (eq? kind 'rally-workers) (eq? target-kind 'point)))
  (define ttag (sat-directive-target-tag sc))
  (cond
    [(or (null? tags)
         (and (not point-rally?)
              (or (not (exact-integer? ttag)) (<= ttag 0)))) ; physics: invalid unit/target tag guard
     #f]
    [else
     (define ab-id (if (eq? kind 'rally-workers) 3690 3666)) ; physics: 3690 RALLY_WORKERS, 3666 HARVEST_GATHER
     (define prio (if (sat-directive-urgent? sc) 1 2)) ; governor-param: P1 urgent vs P2 routine saturation
     (define grp-id
       (if (eq? kind 'rally-workers)
           (base-id->per-base-macro-id base-id)
           base-id))
     (make-intent-cmd #:source (if (eq? kind 'rally-workers) 'macro-rally 'macro-sat)
                      #:priority prio
                      #:squad-or-group-id grp-id
                      #:unit-tags tags
                      #:ability-id ab-id
                      #:target-kind (if point-rally? 'point 'unit)
                      #:target-x base-x
                      #:target-y base-y
                      #:target-unit-tag (if point-rally? 0 ttag))]))

;; Maps `tactical-command-batch` (`lib/tactics/tactics-types.rkt`) into `intent-cmd`.
(define (tactical-batch->intent-cmd batch)
  (define tags
    (filter (lambda (t) (and (exact-integer? t) (> t 0)))
            (tactical-command-batch-unit-tags batch)))
  (cond
    [(null? tags) #f]
    [else
     (define kind (tactical-command-batch-kind batch))
     (define asym (tactical-command-batch-ability-sym batch))
     (define req-vp? (tactical-command-batch-requires-viewport? batch))
     (define sq-id (tactical-command-batch-squad-id batch))
     (define urgent-retreat-batch?
       (and (not req-vp?)
            (eq? kind 'batch-move)
            (or (memq asym '(urgent-retreat disengage-retreat))
                (memq sq-id '(urgent-retreat disengage-retreat)))))
     (define support?
       (and (eq? kind 'batch-attack-pos) (not req-vp?)
            (eq? (tactical-command-batch-selection-mode batch) 'control-group-support)))
     (define src
       (cond
         [support? 'tactical-support]
         [(and req-vp? (eq? asym 'aoe-dodge)) 'tactical-dodge]
         [req-vp? 'tactical-viewport]
         [urgent-retreat-batch?
          (if (or (eq? asym 'disengage-retreat) (eq? sq-id 'disengage-retreat))
              'disengage-retreat
              'urgent-retreat)]
         [else 'tactical-squad]))
     (define prio
       (cond
         [(eq? sq-id 'nova-ball) 0] ; governor-param: P0 active Nova steering claims tag first
         [(or (and req-vp? (memq kind '(cast-point cast-unit)))
              (memq asym '(guardian-shield aoe-dodge))) 0] ; governor-param: P0 active spells, Guardian Shield, and AoE dodge beat routine A-move under burst cap
         [urgent-retreat-batch? 1] ; governor-param: P1 urgent off-screen retreat claims tag ahead of routine moves
         [(memq kind '(cast-point cast-unit batch-ability-no-target)) 1] ; governor-param: P1 mode/unroot/buff claims tag over P2 move
         [support? 2] ; governor-param: secondary point yields to the primary defense
         [(eq? sq-id 'home-defense) 1]
         [else 2]))
     (define tx (or (tactical-command-batch-target-x batch) 0.0))
     (define ty (or (tactical-command-batch-target-y batch) 0.0))
     (define ttag (tactical-command-batch-target-tag batch))
     (define q? (tactical-command-batch-queue? batch))
     (define split2?
       (eq? (tactical-command-batch-selection-mode batch) 'viewport-box))
     (case kind
       [(batch-attack-pos)
        (make-intent-cmd #:source src
                         #:priority prio
                         #:squad-or-group-id (tactical-command-batch-squad-id batch)
                         #:unit-tags tags
                         #:ability-id (if (eq? asym 'scan-move) 19 23) ; physics: Scan Move or Attack
                         #:target-kind 'point
                         #:target-x tx
                         #:target-y ty
                         #:queue? q?
                         #:allow-2box-split? split2?)]
       [(batch-move)
        (make-intent-cmd #:source src
                         #:priority prio
                         #:squad-or-group-id (tactical-command-batch-squad-id batch)
                         #:unit-tags tags
                         #:ability-id (if (eq? asym 'patrol) 17 16) ; physics: 17 PATROL, 16 MOVE
                         #:target-kind 'point
                         #:target-x tx
                         #:target-y ty
                         #:queue? q?
                         #:allow-2box-split? split2?)]
       [(batch-attack-unit)
        (and (> ttag 0)
             (make-intent-cmd #:source 'tactical-viewport
                              #:priority prio
                              #:squad-or-group-id (tactical-command-batch-squad-id batch)
                              #:unit-tags tags
                              #:ability-id 23 ; physics: SC2 ATTACK unit focus-fire
                              #:target-kind 'unit
                              #:target-x tx
                              #:target-y ty
                              #:target-unit-tag ttag
                              #:queue? q?))]
       [(batch-hold)
        (make-intent-cmd #:source src
                         #:priority prio
                         #:squad-or-group-id (tactical-command-batch-squad-id batch)
                         #:unit-tags tags
                         #:ability-id 18 ; physics: SC2 HOLD_POSITION
                         #:target-kind 'none
                         #:target-x tx
                         #:target-y ty
                         #:queue? q?)]
       [(batch-ability-no-target)
        (define ab-id (resolve-symbol-ability-id 'ability asym))
        (and ab-id
             (make-intent-cmd #:source (if (memv ab-id BOUND-CG-TACTICAL-HOTKEY-NONE-IDS) 'tactical-squad src) ; physics: bound-CG mode/unroot/phase/shade hotkey
                              #:priority prio
                              #:squad-or-group-id (tactical-command-batch-squad-id batch)
                              #:unit-tags tags
                              #:ability-id ab-id
                              #:target-kind 'none
                              #:target-x tx
                              #:target-y ty
                              #:queue? q?))]
       [(cast-point)
        (define ab-id (resolve-symbol-ability-id 'spell asym))
        (and ab-id
             (make-intent-cmd #:source 'tactical-viewport
                              #:priority 1
                              #:squad-or-group-id (tactical-command-batch-squad-id batch)
                              #:unit-tags tags
                              #:ability-id ab-id
                              #:target-kind 'point
                              #:target-x tx
                              #:target-y ty
                              #:queue? q?))]
       [(cast-unit)
        (define ab-id (resolve-symbol-ability-id 'spell asym))
        (and ab-id (> ttag 0)
             (make-intent-cmd #:source 'tactical-viewport
                              #:priority 1
                              #:squad-or-group-id (tactical-command-batch-squad-id batch)
                              #:unit-tags tags
                              #:ability-id ab-id
                              #:target-kind 'unit
                              #:target-x tx
                              #:target-y ty
                              #:target-unit-tag ttag
                              #:queue? q?
                              #:allow-2box-split? split2?))]
       [else #f])]))

(define (salience-req->camera-bid req)
  ((if (field-camera-request? req)
       (lambda (reg x y priority urgent? dwell)
         (field-camera-bid reg x y priority urgent? dwell (field-camera-request-unit-tags req)))
       camera-bid)
   (camera-salience-request-squad-id req)
   (exact->inexact (camera-salience-request-focus-x req))
   (exact->inexact (camera-salience-request-focus-y req))
   (exact->inexact (camera-salience-request-salience req))
   (and (camera-salience-request-urgent-crisis? req) #t)
   (max 1 (camera-salience-request-min-dwell-frames req))))

(define DEFAULT-SQUAD-CG-MAP
  (make-immutable-hasheq
   '((main-army . 1)
     (squad-main . 1)
     (harass-prong-a . 2)
     (harass-prong . 2)
     (harass-prong-b . 2)
     (home-defense . 3)
     (squad-home . 3)
     (reinforce-staging . 0)
     (rally-wave . 0)
     (casters . 6)
     (caster-core . 6)
     (detectors-support . 7)
     (siege-line . 7)
     (worker-scout . 9)
     (watchtower-scout . 9)
     (recon-scout . 9))))

(define (attention-feedback->tactical-budget fb [assigned-cgs DEFAULT-SQUAD-CG-MAP])
  (define free? (current-free-camera?))
  (define fix? (or free? (attention-feedback-fixation-ready? fb)))
  (define step-ev (attention-feedback-apm-step-budget-events fb))
  (define max-on (if fix? (min 6 (quotient step-ev 2)) 0)) ; pro-data: <= 6 batched on-screen squad/caster/focus cmds/step (<= 1,800 APM instantaneous, <8ms step budget)
  (define max-off (min 3 (quotient step-ev 3))) ; pro-data: <= 3 coarse minimap multiprong/convoy cmds/step
  (fairplay-tactical-budget
   (attention-feedback-frame fb)
   (if free? 0.0 (attention-feedback-cam-x fb))
   (if free? 0.0 (attention-feedback-cam-y fb))
   (if free? +inf.0 (attention-feedback-viewport-w fb))
   (if free? +inf.0 (attention-feedback-viewport-h fb))
   fix?
   (and (not free?) (attention-feedback-focused-region-id fb))
   (if free? step-ev max-on)
   (if free? step-ev max-off)
   assigned-cgs))

;; =============================================================================
;; 4. Main Human Attention Controller State & Step Pipeline
;; =============================================================================

(struct attention-controller
  (profile
   cam-sched
   sel-batcher
   offscreen-queued-count
   last-feedback
   last-telemetry)
  #:mutable
  #:transparent)

(define (build-feedback-snapshot prof sched sb frame)
  (attention-feedback
   frame
   (camera-scheduler-cam-x sched)
   (camera-scheduler-cam-y sched)
   FAIRPLAY-VIEWPORT-WIDTH
   FAIRPLAY-VIEWPORT-HEIGHT
   (or (current-free-camera?) (camera-scheduler-fixation-ready? sched prof frame))
   (camera-scheduler-focused-region-id sched)
   (if (current-free-camera?) 0 (camera-scheduler-dwell-remaining-loops sched frame))
   (selection-batcher-rolling-60s-apm sb frame)
   (selection-batcher-rolling-60s-epm sb frame)
   (camera-scheduler-rolling-60s-spm sched frame)
   (selection-batcher-step-budget-events sb prof frame)
   (selection-batcher-control-groups-hash sb)))

(define (build-telemetry-snapshot sched sb offscreen-queued)
  (fairplay-telemetry
   (selection-batcher-total-cmds sb)
   (camera-scheduler-total-moves sched)
   (selection-batcher-total-apm-events sb)
   (selection-batcher-total-epm-events sb)
   (selection-batcher-noop-suppressed sb)
   offscreen-queued
   (selection-batcher-budget-deferred sb)
   (selection-batcher-apm-peak sb)
   (selection-batcher-epm-peak sb)
   (camera-scheduler-spm-peak sched)))

(define (make-human-attention-controller
         #:profile [profile (make-pro-fairplay-profile 'Terran)]
         #:initial-cam-x [cam-x 32.0] ; physics: default main-base spawn X
         #:initial-cam-y [cam-y 32.0]) ; physics: default main-base spawn Y
  (define sched (make-camera-scheduler #:initial-x cam-x #:initial-y cam-y))
  (define sb (make-selection-batcher))
  (define fb (build-feedback-snapshot profile sched sb 0))
  (define tel (build-telemetry-snapshot sched sb 0))
  (attention-controller profile sched sb 0 fb tel))

(define STAGED-XFER-EXPIRE-LOOPS 672) ; governor-param: 672f (30.0s) cross-base staged worker transfer window
(define STEP-RESULT-EMITTED-SIGS-HT (make-weak-hasheq))
(define CTRL-LAST-EMITTED-SIGS-HT (make-weak-hasheq))
(define CTRL-STAGED-XFER-WORKERS-HT (make-weak-hasheq))
(define CTRL-TOUR-TAGS (make-weak-hasheq))
(define CTRL-WORKER-WAITS (make-weak-hasheq))
(define CTRL-PENDING-SELECTIONS (make-weak-hasheq))
(struct worker-visit-wait (request since last) #:transparent)

(define (ctrl-staged-xfer-ht ctrl)
  (hash-ref! CTRL-STAGED-XFER-WORKERS-HT ctrl (lambda () (make-hasheqv))))

(define (wire-cmds->emitted-cmd-sigs wire-cmds)
  (for*/hash ([cmd (in-list (if (list? wire-cmds) wire-cmds '()))]
              #:when (fairplay-unit-cmd? cmd)
              [ab-id (in-value (fairplay-unit-cmd-ability-id cmd))]
              [sig-val (in-value (vector (fairplay-unit-cmd-target-kind cmd)
                                         (fairplay-unit-cmd-target-x cmd)
                                         (fairplay-unit-cmd-target-y cmd)
                                         (fairplay-unit-cmd-target-unit-tag cmd)))]
              [utag (in-list (fairplay-unit-cmd-unit-tags cmd))])
    (values (cons utag ab-id) sig-val)))

(define (squad-click-sent? result batch)
  ;; A partially selected group still spent a click. Another order by
  ;; the same actor does not count, even if the ability is identical.
  (define it (tactical-batch->intent-cmd batch))
  (and it (eq? (intent-cmd-target-kind it) 'point)
       (point-click-sent? result it)))

(define (point-click-sent? result it)
  (define x (intent-cmd-target-x it))
  (define y (intent-cmd-target-y it))
  (for/or ([cmd (in-list (fairplay-step-result-wire-unit-commands result))])
    (define cx (fairplay-unit-cmd-target-x cmd))
    (define cy (fairplay-unit-cmd-target-y cmd))
    (and (eq? 'point (fairplay-unit-cmd-target-kind cmd))
         (= (intent-cmd-ability-id it) (fairplay-unit-cmd-ability-id cmd))
         (eq? (intent-cmd-queue? it) (fairplay-unit-cmd-queue? cmd))
         (or (and (= x cx) (= y cy))
             (and (= (fairplay-minimap-coordinate x) cx)
                  (= (fairplay-minimap-coordinate y) cy)))
         (for/or ([tag (in-list (fairplay-unit-cmd-unit-tags cmd))])
           (and (memv tag (intent-cmd-unit-tags it)) #t)))))

(define (fairplay-step-result-emitted-cmd-sigs res)
  (or (and (fairplay-step-result? res)
           (hash-ref STEP-RESULT-EMITTED-SIGS-HT res #f))
      (if (fairplay-step-result? res)
          (wire-cmds->emitted-cmd-sigs (fairplay-step-result-wire-unit-commands res))
          (hash))))

(define (emitted-cmd-sig-present? sigs actor-tag ability-id)
  (cond
    [(hash? sigs) (and (hash-ref sigs (cons actor-tag ability-id) #f) #t)]
    [(set? sigs) (set-member? sigs (cons actor-tag ability-id))]
    [(list? sigs) (and (member (cons actor-tag ability-id) sigs) #t)]
    [else #f]))

(define (emitted-cmd-sig-point-near? sigs actor-tag ability-id tx ty [tol 2.5]) ; physics: <=2.5t target point match tolerance
  (cond
    [(hash? sigs)
     (define v (hash-ref sigs (cons actor-tag ability-id) #f))
     (and (vector? v)
          (>= (vector-length v) 3)
          (eq? (vector-ref v 0) 'point)
          (real? (vector-ref v 1))
          (real? (vector-ref v 2))
          (<= (fairplay-dist2d (exact->inexact (vector-ref v 1))
                               (exact->inexact (vector-ref v 2))
                               (exact->inexact tx)
                               (exact->inexact ty))
              (exact->inexact tol)))]
    [else #f]))

(define (reset-human-attention-controller! ctrl
                                           #:initial-cam-x [cam-x 32.0] ; physics: default spawn X
                                           #:initial-cam-y [cam-y 32.0] ; physics: default spawn Y
                                           #:sync-wire-cam? [sync-wire? #f])
  (define prof (attention-controller-profile ctrl))
  (define sched (attention-controller-cam-sched ctrl))
  (define sb (attention-controller-sel-batcher ctrl))
  (hash-remove! CTRL-TOUR-TAGS ctrl)
  (hash-remove! CTRL-LAST-EMITTED-SIGS-HT ctrl)
  (hash-remove! CTRL-STAGED-XFER-WORKERS-HT ctrl)
  (hash-remove! CTRL-WORKER-WAITS ctrl)
  (hash-remove! CTRL-PENDING-SELECTIONS ctrl)
  (reset-camera-scheduler! sched #:initial-x cam-x #:initial-y cam-y #:sync-wire-cam? sync-wire?)
  (reset-selection-batcher! sb)
  (set-attention-controller-offscreen-queued-count! ctrl 0) ; physics: 0 initial offscreen queue
  (set-attention-controller-last-feedback! ctrl (build-feedback-snapshot prof sched sb 0)) ; physics: frame 0 snapshot
  (set-attention-controller-last-telemetry! ctrl (build-telemetry-snapshot sched sb 0)) ; physics: 0 initial offscreen count
  (void))

(define (attention-controller-feedback ctrl [frame #f])
  (define last-fb (attention-controller-last-feedback ctrl))
  (if (and (exact-integer? frame)
           (or (current-free-camera?) (> frame (attention-feedback-frame last-fb))))
      (build-feedback-snapshot (attention-controller-profile ctrl)
                               (attention-controller-cam-sched ctrl)
                               (attention-controller-sel-batcher ctrl)
                               frame)
      last-fb))

(define (attention-controller-telemetry ctrl)
  (attention-controller-last-telemetry ctrl))

(define (attention-controller-bind-control-group!
         ctrl idx tags
         #:append? [append? #t]
         #:steal-from-cgs [steal-from-cgs '()])
  (selection-batcher-bind-group! (attention-controller-sel-batcher ctrl)
                                 idx tags
                                 #:append? append?
                                 #:steal-from-cgs steal-from-cgs)
  (define prof (attention-controller-profile ctrl))
  (define sched (attention-controller-cam-sched ctrl))
  (define sb (attention-controller-sel-batcher ctrl))
  (define f (attention-feedback-frame (attention-controller-last-feedback ctrl)))
  (set-attention-controller-last-feedback! ctrl (build-feedback-snapshot prof sched sb f))
  (void))

(define (attention-controller-egg-hotkey-bind!
         ctrl egg-tags [target-cg 1]
         #:fp [fp #f]
         #:unit-sym [unit-sym #f]
         #:steal-from-cgs [steal-from-cgs '()])
  (define sb (attention-controller-sel-batcher ctrl))
  (define bound
    (selection-batcher-egg-hotkey-bind! sb egg-tags target-cg
                                        #:fp fp
                                        #:unit-sym unit-sym
                                        #:steal-from-cgs steal-from-cgs))
  (when (pair? bound)
    (define prof (attention-controller-profile ctrl))
    (define sched (attention-controller-cam-sched ctrl))
    (define f (attention-feedback-frame (attention-controller-last-feedback ctrl)))
    (set-attention-controller-last-feedback! ctrl (build-feedback-snapshot prof sched sb f)))
  bound)

(define (fp-rec-xy r)
  (cond
    [(fp-entry? r) (values (fp-entry-x r) (fp-entry-y r) #t)]
    [(hash? r)
     (define rx (hash-ref r 'x #f))
     (define ry (hash-ref r 'y #f))
     (if (and (real? rx) (real? ry))
         (values (exact->inexact rx) (exact->inexact ry) #t)
         (values 0.0 0.0 #f))]
    [else (values 0.0 0.0 #f)]))

;; Resolves the world anchor `(ax, ay)` of an intent for viewport locality checks.
(define (resolve-intent-viewport-anchor fp it fallback-x fallback-y)
  (define tx (intent-cmd-target-x it))
  (define ty (intent-cmd-target-y it))
  (define ttag (intent-cmd-target-unit-tag it))
  (define unit-tgt-xy
    (and (eq? (intent-cmd-target-kind it) 'unit)
         (> ttag 0) ; physics: positive target unit tag
         (frame-perception? fp)
         (let* ([enemy-by-tag (frame-perception-enemy-by-tag fp)]
                [ally-by-tag (frame-perception-ally-by-tag fp)]
                [tgt-e (or (and (hash? enemy-by-tag) (hash-ref enemy-by-tag ttag #f))
                           (and (hash? ally-by-tag) (hash-ref ally-by-tag ttag #f)))])
           (and tgt-e
                (let-values ([(ex ey eok?) (fp-rec-xy tgt-e)])
                  (and eok? (cons ex ey)))))))
  (cond
    [unit-tgt-xy
     (values (car unit-tgt-xy) (cdr unit-tgt-xy) #t)]
    [(or (not (= tx 0.0)) (not (= ty 0.0))) ; physics: non-origin explicit target coordinate
     (values tx ty #t)]
    [(not (frame-perception? fp))
     (values fallback-x fallback-y #f)]
    [else
     (define ttag (intent-cmd-target-unit-tag it))
     (define enemy-by-tag (frame-perception-enemy-by-tag fp))
     (define ally-by-tag (frame-perception-ally-by-tag fp))
     (define tgt-e
       (and (> ttag 0)
            (or (and (hash? enemy-by-tag) (hash-ref enemy-by-tag ttag #f))
                (and (hash? ally-by-tag) (hash-ref ally-by-tag ttag #f)))))
     (define-values (ex ey eok?) (fp-rec-xy tgt-e))
     (cond
       [eok?
        (values ex ey #t)]
       [else
        (define tags (intent-cmd-unit-tags it))
        (define actor-e
          (and (pair? tags) (hash? ally-by-tag) (hash-ref ally-by-tag (car tags) #f)))
        (define-values (ax ay aok?) (fp-rec-xy actor-e))
        (define is-unit-gather?
          (and (eq? (intent-cmd-target-kind it) 'unit)
               (memv (intent-cmd-ability-id it) '(166 295 298 1183 3666)))) ; physics: SC2 HARVEST_GATHER ability IDs
        (if (and aok? (not is-unit-gather?))
            (values ax ay #t)
            (values fallback-x fallback-y #f))])]))

(define (priority->camera-salience prio)
  (case prio
    [(0) 0.98] ; governor-param: P0 survival crisis bid
    [(1) 0.80] ; governor-param: P1 core macro / key spell bid
    [(2) 0.62] ; governor-param: P2 squad combat / base saturation bid
    [(3) 0.40] ; governor-param: P3 harass / staging bid
    [else 0.22])) ; governor-param: P4 housekeeping bid

(define (landed-ready-th? r)
  (cond
    [(fp-entry? r)
     (define u (fp-entry-unit r))
     (not (and (hash? u)
               (or (eq? (hash-ref u 'flying? #f) #t)
                   (eq? (hash-ref u 'is-flying #f) #t)
                   (eq? (hash-ref u 'flying #f) #t))))]
    [(hash? r)
     (and (not (eq? (hash-ref r 'flying? #f) #t))
          (not (eq? (hash-ref r 'is-flying #f) #t))
          (not (eq? (hash-ref r 'flying #f) #t)))]
    [else #f]))

(define (point-near-own-ready-th? fp px py)
  (define own-ths (frame-perception-ally-completed-ths fp))
  (and (list? own-ths)
       (for/or ([pth (in-list own-ths)]
                #:when (landed-ready-th? pth))
         (define-values (ox oy ok?) (fp-rec-xy pth))
         (and ok? (<= (fairplay-dist2d px py ox oy) OWN-READY-TH-SAFE-GATHER-RADIUS)))))

(define (point-near-visible-enemy-th? fp px py)
  (define eths (frame-perception-enemy-ths fp))
  (and (list? eths)
       (for/or ([eth (in-list eths)])
         (define-values (ex ey ok?) (fp-rec-xy eth))
         (and ok? (<= (fairplay-dist2d px py ex ey) ENEMY-TH-DRILL-BAN-RADIUS)))))

(define (point-in-enemy-th-drill-ban? fp px py)
  (and (point-near-visible-enemy-th? fp px py)
       (not (point-near-own-ready-th? fp px py))))

;; Rejects worker gather (3666 / 298 / 295 / 166 / 1183) whenever target (tx, ty),
;; target resource unit, OR acting worker lies within 19.0t of any visible enemy
;; TownHall and NOT within 14.0t of an own ready landed TownHall.
(define (enemy-base-mineral-drill-exploit? fp it)
  (and (memv (intent-cmd-ability-id it) '(166 295 298 1183 3666))
       (frame-perception? fp)
       (list? (frame-perception-enemy-ths fp))
       (pair? (frame-perception-enemy-ths fp))
       (let ([tx (intent-cmd-target-x it)]
             [ty (intent-cmd-target-y it)]
             [ttag (intent-cmd-target-unit-tag it)]
             [ally-bt (frame-perception-ally-by-tag fp)]
             [enemy-bt (frame-perception-enemy-by-tag fp)])
         (or (and (or (not (= tx 0.0)) (not (= ty 0.0)))
                  (point-in-enemy-th-drill-ban? fp tx ty))
             (and (> ttag 0)
                  (let ([res-e (or (and (hash? ally-bt) (hash-ref ally-bt ttag #f))
                                   (and (hash? enemy-bt) (hash-ref enemy-bt ttag #f)))])
                    (and res-e
                         (let-values ([(rx ry rok?) (fp-rec-xy res-e)])
                           (and rok? (point-in-enemy-th-drill-ban? fp rx ry))))))
             (and (hash? ally-bt)
                  (for/or ([wtag (in-list (intent-cmd-unit-tags it))])
                    (define w-e (hash-ref ally-bt wtag #f))
                    (and w-e
                         (let-values ([(wx wy wok?) (fp-rec-xy w-e)])
                           (and wok? (point-in-enemy-th-drill-ban? fp wx wy))))))))))

(define (effective-intent-locality it)
  (cond
    [(or (memq (intent-cmd-source it) '(tactical-viewport tactical-dodge))
         (intent-cmd-allow-2box-split? it))
     'viewport-screen]
    [else
     (classify-ability-locality (intent-cmd-ability-id it)
                                (intent-cmd-target-kind it))]))

;; Canonical ready structures that MUST be bound in CG 4..8 for global-hotkey macro.
(define UNBOUND-MACRO-SYNC-STRUCTURE-SYMS
  (list->seteq
   '(;; TownHalls (CG 4)
     command-center orbital-command planetary-fortress
     nexus
     hatchery lair hive
     ;; Production facilities & researchable TechLab addons (CG 5..7)
     barracks factory starport
     barracks-techlab barracks-tech-lab
     factory-techlab factory-tech-lab
     starport-techlab starport-tech-lab
     gateway warp-gate warpgate robotics-facility stargate
     ;; Tech & upgrade structures (CG 8)
     engineering-bay armory ghost-academy fusion-core
     forge cybernetics-core twilight-council robotics-bay robotics-support-bay
     fleet-beacon templar-archive templar-archives dark-shrine
     evolution-chamber spire greater-spire hydralisk-den
     lurker-den lurker-den-mp infestation-pit ultralisk-cavern
     baneling-nest roach-warren spawning-pool nydus-network)))

(define UNBOUND-PRIORITY-PRODUCER-SYMS
  (list->seteq
   '(hatchery lair hive
     robotics-facility stargate factory starport barracks
     gateway warp-gate warpgate
     evolution-chamber engineering-bay armory forge cybernetics-core twilight-council
     spire greater-spire infestation-pit lurker-den lurker-den-mp hydralisk-den
     robotics-bay robotics-support-bay fleet-beacon
     fusion-core ghost-academy templar-archive templar-archives)))

(define UNBOUND-TOWNHALL-SYMS
  (list->seteq
   '(command-center orbital-command planetary-fortress
     nexus)))

(define (cluster-unbound-sync-centroid seed cands)
  (define sx (car seed))
  (define sy (cdr seed))
  (define pass1
    (filter (lambda (pt)
              (and (<= (abs (- (car pt) sx)) 20.0) ; physics: <=20.0t co-screen horizontal span
                   (<= (abs (- (cdr pt) sy)) 16.0) ; physics: <=16.0t co-screen vertical span
                   (<= (fairplay-dist2d sx sy (car pt) (cdr pt)) 18.0))) ; physics: <=18.0t pair span
            cands))
  (define n1 (max 1 (length pass1)))
  (define mx1 (/ (for/sum ([pt (in-list pass1)]) (car pt)) (exact->inexact n1)))
  (define my1 (/ (for/sum ([pt (in-list pass1)]) (cdr pt)) (exact->inexact n1)))
  (define pass2
    (filter (lambda (pt)
              (and (<= (fairplay-dist2d mx1 my1 (car pt) (cdr pt)) UNBOUND-SYNC-CLUSTER-RADIUS-TILES)
                   (<= (abs (- (cdr pt) my1)) 8.0))) ; physics: <=8.0t half-height margin inside 24x18 viewport
            cands))
  (define cluster
    (if (and (pair? pass2) (member seed pass2))
        pass2
        (filter (lambda (pt)
                  (and (<= (fairplay-dist2d sx sy (car pt) (cdr pt)) UNBOUND-SYNC-CLUSTER-RADIUS-TILES)
                       (<= (abs (- (cdr pt) sy)) 8.0))) ; physics: <=8.0t half-height margin
                cands)))
  (define eff-cluster (if (pair? cluster) cluster (list seed)))
  (define n2 (length eff-cluster))
  (define cx (/ (for/sum ([pt (in-list eff-cluster)]) (car pt)) (exact->inexact n2)))
  (define cy (/ (for/sum ([pt (in-list eff-cluster)]) (cdr pt)) (exact->inexact n2)))
  (if (and (<= (fairplay-dist2d cx cy sx sy) UNBOUND-SYNC-CLUSTER-RADIUS-TILES)
           (in-fairplay-viewport? cx cy sx sy))
      (cons cx cy)
      seed))

(define (fp-rec-tag r)
  (cond
    [(fp-entry? r) (fp-entry-tag r)]
    [(hash? r) (hash-ref r 'id (lambda () (hash-ref r 'tag 0)))]
    [else 0]))

(define (fp-rec-sym r)
  (define raw
    (cond
      [(fp-entry? r) (fp-entry-sym r)]
      [(hash? r) (hash-ref r 'type (lambda () (hash-ref r 'unit-type 'unknown)))]
      [else 'unknown]))
  (cond
    [(symbol? raw) raw]
    [(string? raw) (string->symbol (string-downcase raw))]
    [else 'unknown]))

(define (fp-ready-landed-structure? r)
  (define u
    (cond
      [(fp-entry? r) (fp-entry-unit r)]
      [(hash? r) r]
      [else #f]))
  (and (hash? u)
       (not (eq? (hash-ref u 'flying? #f) #t))
       (not (eq? (hash-ref u 'is-flying #f) #t))
       (not (eq? (hash-ref u 'flying #f) #t))
       (not (eq? (hash-ref u 'under-construction #f) #t))
       (not (eq? (hash-ref u 'is-completed #t) #f))
       (let ([bp (or (hash-ref u 'build-progress #f)
                     (hash-ref u 'build_progress #f))])
         (or (not (real? bp))
             (>= (exact->inexact bp) 0.999))))) ; physics: >= 99.9% SC2 completed structure progress

;; Scans ready owned combat/tech producers, TownHalls, and unbound global-hotkey intent
;; producers so newly completed off-screen producers win a 12-loop bind glance (`0.89` salience,
;; `<= 10.0t` centroid cluster) ahead of TownHalls to sync CG 4..8.
(define (synthesize-unbound-macro-sync-bids sb fp cam-x0 cam-y0 fix0? fp-live-units? larva-at-cg4-fn intents
                                            [spm0 0.0])
  (cond
    [(not fp-live-units?) '()]
    [else
     (define cgs-ht (selection-batcher-control-groups-hash sb))
     (define bound-set
       (for/fold ([s (seteqv)]) ([(_idx tags) (in-hash cgs-ht)])
         (for/fold ([s2 s]) ([t (in-list tags)])
           (set-add s2 t))))
     (define seen-tags (mutable-seteqv))
     (define rev-cands '())
     (define has-unbound-prod-or-tech? #f)
     (define blocked-prod-seed #f)
     (define (push-cand! x y [is-prod-or-tech? #f])
       (unless (and fix0? (in-fairplay-viewport? cam-x0 cam-y0 x y))
         (when is-prod-or-tech?
           (set! has-unbound-prod-or-tech? #t))
         (set! rev-cands (cons (cons x y) rev-cands))))
     (define (scan-bldg-list! entries sym-pred is-prod-or-tech?)
       (when (list? entries)
         (for ([e (in-list entries)])
           (define t (fp-rec-tag e))
           (define sym (fp-rec-sym e))
           (when (and (> t 0)
                      (not (set-member? seen-tags t))
                      (not (set-member? bound-set t))
                      (fp-ready-landed-structure? e)
                      (set-member? UNBOUND-MACRO-SYNC-STRUCTURE-SYMS sym)
                      (sym-pred sym))
             (set-add! seen-tags t)
             (define-values (bx by ok?) (fp-rec-xy e))
             (when ok?
               (push-cand! bx by is-prod-or-tech?))))))
     (define (priority-prod-sym? s) (set-member? UNBOUND-PRIORITY-PRODUCER-SYMS s))
     (define (secondary-prod-tech-sym? s)
       (and (not (set-member? UNBOUND-PRIORITY-PRODUCER-SYMS s))
            (not (set-member? UNBOUND-TOWNHALL-SYMS s))))
     (define (townhall-sym? s) (set-member? UNBOUND-TOWNHALL-SYMS s))
     ;; Priority: Combat & Capital Tech Producers (incl. Zerg Hatchery/Lair/Hive) -> Secondary Tech/Upgrades -> TownHalls -> Intent Actors
     (scan-bldg-list! (frame-perception-ally-prod-bldgs fp) priority-prod-sym? #t)
     (scan-bldg-list! (frame-perception-ally-completed-ths fp) priority-prod-sym? #t)
     (scan-bldg-list! (frame-perception-ally-ths fp) priority-prod-sym? #t)
     (scan-bldg-list! (frame-perception-ally-tech-bldgs fp) priority-prod-sym? #t)
     (scan-bldg-list! (frame-perception-ally-prod-bldgs fp) secondary-prod-tech-sym? #t)
     (scan-bldg-list! (frame-perception-ally-tech-bldgs fp) secondary-prod-tech-sym? #t)
     (scan-bldg-list! (frame-perception-ally-completed-ths fp) townhall-sym? #f)
     (scan-bldg-list! (frame-perception-ally-ths fp) townhall-sym? #f)
     (define ally-bt (and (frame-perception? fp) (frame-perception-ally-by-tag fp)))
     (for ([it (in-list intents)])
       (when (and (not (enemy-base-mineral-drill-exploit? fp it))
                  (eq? (effective-intent-locality it) 'global-hotkey)
                  (not (eq? (intent-cmd-source it) 'tactical-squad))
                  (not (memv (intent-cmd-ability-id it) BOUND-CG-TACTICAL-HOTKEY-NONE-IDS))) ; physics: bound-CG mode/unroot/phase/shade hotkey never forces camera jump
         (define tags (intent-cmd-unit-tags it))
         (when (and (pair? tags)
                    (not (larva-at-cg4-fn tags)))
           (define unbound-tags
             (filter (lambda (t)
                       (and (not (set-member? bound-set t))
                            (not (larva-at-cg4-fn (list t)))))
                     tags))
           (when (pair? unbound-tags)
             (define pushed-any? #f)
             (when (hash? ally-bt)
               (for ([ut (in-list unbound-tags)])
                 (define ue (hash-ref ally-bt ut #f))
                 (when ue
                   (define-values (ux uy uok?) (fp-rec-xy ue))
                   (when uok?
                     (define usym (fp-rec-sym ue))
                     (define u-prod?
                       (and (fp-ready-landed-structure? ue)
                            (set-member? UNBOUND-MACRO-SYNC-STRUCTURE-SYMS usym)
                            (not (set-member? UNBOUND-TOWNHALL-SYMS usym))))
                     (when (and u-prod?
                                (not blocked-prod-seed)
                                (not (and fix0? (in-fairplay-viewport? cam-x0 cam-y0 ux uy))))
                       (set! blocked-prod-seed (cons ux uy)))
                     (unless (set-member? seen-tags ut)
                       (set-add! seen-tags ut)
                       (set! pushed-any? #t)
                       (push-cand! ux uy u-prod?))))))
             (unless pushed-any?
               (define-values (ax ay has-xy?)
                 (resolve-intent-viewport-anchor fp it cam-x0 cam-y0))
               (when has-xy?
                 (push-cand! ax ay #f)))))))
     (define cands (reverse rev-cands))
     (cond
       [(null? cands) '()]
       [else
        ;; Hold steady on an unbound target already inside `(cam-x0, cam-y0)` during 4f fixation,
        ;; otherwise cluster co-screen unbound buildings within 10.0t around the centroid.
        (define onscreen-during-fix?
          (and (not fix0?)
               (ormap (lambda (pt)
                        (in-fairplay-viewport? cam-x0 cam-y0 (car pt) (cdr pt)))
                      cands)))
        (define seed-pt (or blocked-prod-seed (car cands)))
        (define chosen
          (if onscreen-during-fix?
              (cons cam-x0 cam-y0)
              (cluster-unbound-sync-centroid seed-pt cands)))
        (define sync-sal
          (if has-unbound-prod-or-tech?
              UNBOUND-PRODUCER-SYNC-SALIENCE
              UNBOUND-MACRO-SYNC-SALIENCE))
        (list (camera-bid 'unbound-macro-sync
                          (car chosen)
                          (cdr chosen)
                          sync-sal
                          #f
                          UNBOUND-MACRO-SYNC-MIN-DWELL-LOOPS))])]))

;; Extracts owned TownHall `(cons base-id (cons x y))` list from FramePerception
;; for periodic human macro/saturation base-tour scheduling.
(define (extract-owned-base-tour-targets fp)
  (if (and (frame-perception? fp) (list? (frame-perception-ally-ths fp)))
      (for/fold ([acc '()]) ([e (in-list (frame-perception-ally-ths fp))]
                             [idx (in-naturals 1)])
        (define-values (bx by ok?) (fp-rec-xy e))
        (if ok?
            (cons (cons (string->symbol (format "base-~a" idx))
                        (cons bx by))
                  acc)
            acc))
      '()))

(define (resolve-per-base-macro-region fp ax ay raw-reg)
  (cond
    [(and (symbol? raw-reg)
          (let ([s (symbol->string raw-reg)])
            (and (>= (string-length s) 11) ; governor-param: "base-macro-" prefix length
                 (string=? (substring s 0 11) "base-macro-")))) ; governor-param: already partitioned key
     raw-reg]
    [(and (frame-perception? fp)
          (list? (frame-perception-ally-ths fp))
          (pair? (frame-perception-ally-ths fp)))
     (define-values (best-idx best-d)
       (for/fold ([bi #f] [bd +inf.0])
                 ([e (in-list (frame-perception-ally-ths fp))]
                  [idx (in-naturals 1)]) ; physics: 1-based TownHall index
         (define-values (bx by ok?) (fp-rec-xy e))
         (if ok?
             (let ([d (fairplay-dist2d ax ay bx by)])
               (if (< d bd) (values idx d) (values bi bd)))
             (values bi bd))))
     (if (and best-idx (<= best-d 18.0)) ; physics: <=18.0t base resource/production cluster radius
         (string->symbol (format "base-macro-~a" best-idx))
         (string->symbol (format "base-macro-~a-~a"
                                 (exact-round (/ ax 16.0)) ; physics: 16t spatial sector bucket
                                 (exact-round (/ ay 16.0)))))] ; physics: 16t spatial sector bucket
    [(and (symbol? raw-reg) (not (memq raw-reg '(default base-macro))))
     (base-id->per-base-macro-id raw-reg)]
    [(or (not (= ax 0.0)) (not (= ay 0.0))) ; physics: non-origin world coordinate
     (string->symbol (format "base-macro-~a-~a"
                             (exact-round (/ ax 16.0)) ; physics: 16t spatial sector bucket
                             (exact-round (/ ay 16.0))))] ; physics: 16t spatial sector bucket
    [else 'base-macro-1]))

;; Coalesces same-base on-screen `'macro-sat` intents that share `(ability-id, target-kind, target-unit-tag, queue?)`
;; into multi-worker box-click intents before enforcing `selection-batcher-base-sat-ready?`.
(define (coalesce-base-sat-intents sat-intents waiting)
  (define buckets (make-hash))
  (define key-order-rev '())
  (for ([it (in-list sat-intents)])
    (define k
      (list (intent-cmd-ability-id it)
            (intent-cmd-target-kind it)
            (intent-cmd-target-unit-tag it)
            (if (eq? (intent-cmd-target-kind it) 'point)
                (cons (exact-round (intent-cmd-target-x it))
                      (exact-round (intent-cmd-target-y it)))
                #f)
            (intent-cmd-queue? it)))
    (unless (hash-has-key? buckets k)
      (set! key-order-rev (cons k key-order-rev)))
    (hash-update! buckets k (lambda (prev) (cons it prev)) '()))
  (define coalesced
    (for/list ([k (in-list (reverse key-order-rev))])
      (define grp-its (reverse (hash-ref buckets k '())))
      (define first-it (car grp-its))
      (if (= (length grp-its) 1) ; physics: single-intent bucket fast path
          first-it
          (let ([merged-tags
                 (remove-duplicates
                  (apply append (map intent-cmd-unit-tags grp-its))
                  =)]
                [best-prio (apply min (map intent-cmd-priority grp-its))])
            (struct-copy intent-cmd first-it
                         [priority best-prio]
                         [unit-tags merged-tags])))))
  ;; When a visit cannot fit every click, prefer the click that
  ;; restarts more idle workers within the same priority. Count only
  ;; eligible workers left after viewport and selection checks.
  (define (idle-count it)
    (for/sum ([tag (in-list (intent-cmd-unit-tags it))]
              #:when (hash-has-key? waiting tag))
      1))
  (define ranked
    (if (> (length coalesced) MAX-COALESCED-SAT-BATCHES-PER-VISIT)
        (sort coalesced > #:key idle-count #:cache-keys? #t)
        coalesced))
  (sort ranked < #:key intent-cmd-priority))

(define (harvest-gather-intent? it)
  (and (eq? (intent-cmd-target-kind it) 'unit)
       (memv (intent-cmd-ability-id it) '(166 295 298 1183 3666)) ; physics: SC2 HARVEST_GATHER ability IDs
       #t))

(define (resolve-per-base-econ-region fp ax ay raw-reg)
  (cond
    [(and (frame-perception? fp)
          (list? (frame-perception-ally-ths fp))
          (pair? (frame-perception-ally-ths fp)))
     (define-values (best-idx best-d)
       (for/fold ([bi #f] [bd +inf.0])
                 ([e (in-list (frame-perception-ally-ths fp))]
                  [idx (in-naturals 1)]) ; physics: 1-based TownHall index
         (define-values (bx by ok?) (fp-rec-xy e))
         (if ok?
             (let ([d (fairplay-dist2d ax ay bx by)])
               (if (< d bd) (values idx d) (values bi bd)))
             (values bi bd))))
     (if (and best-idx (<= best-d 18.0)) ; physics: <=18.0t base resource cluster radius
         (string->symbol (format "base-~a" best-idx))
         (if (eq? raw-reg 'default) 'base-1 raw-reg))]
    [(eq? raw-reg 'default) 'base-1]
    [else raw-reg]))

(define (worker-staged-for-xfer? staged-ht t frame)
  (define sf (and (hash? staged-ht) (hash-ref staged-ht t #f)))
  (and (exact-integer? sf)
       (>= frame sf)
       (<= (- frame sf) STAGED-XFER-EXPIRE-LOOPS)))

(define air-defense-build-ids
  (for/list ([sym '(spore-crawler missile-turret photon-cannon)])
    (hash-ref BUILD-ABILITY-BY-SYM sym)))

(define construction-abilities (list->seteqv (hash-values BUILD-ABILITY-BY-SYM)))

;; Share the same wait and cooldown across worker visits. A miner about
;; to build can still be gathering. Only a gather request requires idle
;; status and allows staging the selection at another base.
(define (delayed-worker-visit fp staged-ht previous current frame it ax ay)
  (define gather?
    (and (eq? (intent-cmd-source it) 'macro-sat)
         (= (intent-cmd-priority it) 1) ; governor-param: urgent saturation only
         (harvest-gather-intent? it)))
  (define defense?
    (and (eq? (intent-cmd-source it) 'macro-build)
         (<= (intent-cmd-priority it) 1) ; governor-param: survival or core defense only
         (eq? (intent-cmd-target-kind it) 'point)
         (memv (intent-cmd-ability-id it) air-defense-build-ids)))
  (and (or gather? defense?)
       (not (intent-cmd-queue? it))
       (let ([request (list (intent-cmd-ability-id it) (intent-cmd-target-unit-tag it)
                            (intent-cmd-target-x it) (intent-cmd-target-y it))])
         (for/fold ([ready? #f]) ([tag (in-list (intent-cmd-unit-tags it))]
                                  #:do [(define u (fp-ally-unit-by-tag fp tag))]
                                  #:when (and (hash? u)
                                              (not (hash-ref u 'in-transit? #f))
                                              (or defense?
                                                  (and (zero? (hash-ref u 'order-ability-id 0))
                                                       (null? (hash-ref u 'orders '()))))))
           (define old (hash-ref previous tag #f))
           (define staged (and gather? (hash-ref staged-ht tag #f)))
           (define since
             (if (and old (equal? request (worker-visit-wait-request old))
                      (<= (worker-visit-wait-last old) frame)
                      (<= (- frame (worker-visit-wait-since old)) STAGED-XFER-EXPIRE-LOOPS))
                 (max (worker-visit-wait-since old) (or staged 0))
                 frame))
           (hash-set! current tag (worker-visit-wait request since frame))
           (define-values (ux uy ok?) (fp-rec-xy u))
           (or ready?
               (and ok? (>= (- frame since) URGENT-ECON-GLANCE-INTERVAL-LOOPS)
                    (or staged (in-fairplay-viewport? ax ay ux uy 23.0 15.0)) ; physics: worker selection inset
                    (if gather? staged-idle-transfer-bid delayed-defense-bid)))))))

(define (resolve-harvest-camera-bid-xy fp fp-live-units? bound it ax ay)
  (cond
    [(or (not fp-live-units?)
         (not (harvest-gather-intent? it))
         (intent-cmd-queue? it))
     (values ax ay #t)]
    [else
     (define ally-bt (frame-perception-ally-by-tag fp))
     (define co-mid-pt #f)
     (define has-direct-coscreen? #f)
     (define has-unpos-tag? #f)
     (define has-bound? #f)
     (define far-unstaged-pts '())
     (for ([t (in-list (intent-cmd-unit-tags it))])
       (define e (hash-ref ally-bt t #f))
       (cond
         [(not e) (set! has-unpos-tag? #t)]
         [(set-member? bound t) (set! has-bound? #t)]
         [else
          (define-values (ux uy uok?) (fp-rec-xy e))
          (cond
            [(not uok?) (set! has-unpos-tag? #t)]
            [(and (<= (abs (- ux ax)) 11.5) (<= (abs (- uy ay)) 7.5)) ; physics: <=11.5x7.5t co-screen around target inside 23x15 inset
             (set! has-direct-coscreen? #t)]
            [(and (<= (abs (- ux ax)) 22.0) (<= (abs (- uy ay)) 14.0)) ; physics: <=22.0x14.0t co-screen via midpoint viewport
             (unless co-mid-pt
               (set! co-mid-pt (cons (* 0.5 (+ ux ax)) (* 0.5 (+ uy ay)))))] ; physics: geometric midpoint between worker and patch
            [else
             (set! far-unstaged-pts (cons (cons ux uy) far-unstaged-pts))])]))
     (cond
       [(or has-direct-coscreen? has-unpos-tag? has-bound?) (values ax ay #t)]
       [co-mid-pt (values (car co-mid-pt) (cdr co-mid-pt) #t)]
       [(pair? far-unstaged-pts)
        (define pt0 (car (reverse far-unstaged-pts)))
        (values (car pt0) (cdr pt0) #t)]
       [else (values 0.0 0.0 #f)])]))

;; Offline replay observers see the scheduler inputs and the viewport used
;; for commands. A camera move can take effect after those commands.
(define current-attention-observer (make-parameter #f))

;; Keep only tags between steps. Recheck vision and positions on every
;; visit so a lost contact never sends the camera into fog. Each hall
;; gets its own turn. A single view covers all nearby non-hall units.
(define (step-free-tour! ctrl fp frame)
  (define own (frame-perception-ally-by-tag fp))
  (define enemy (frame-perception-enemy-by-tag fp))
  (define halls (for/hasheqv ([u (in-list (frame-perception-ally-ths fp))])
                  (values (fp-rec-tag u) #t)))
  (define (visible tag)
    (define u (or (hash-ref own tag #f) (hash-ref enemy tag #f)))
    (and u (eqv? (hash-ref u 'display-type 1) 1)
         (not (hash-ref u 'snapshot? #f))
         (not (hash-ref u 'is-shimmer? #f))
         (not (hash-ref u 'in-transit? #f))
         (real? (hash-ref u 'x #f)) (real? (hash-ref u 'y #f))
         u))
  (define pending
    (and (>= frame (attention-feedback-frame (attention-controller-last-feedback ctrl)))
         (memf visible (hash-ref CTRL-TOUR-TAGS ctrl '()))))
  (define tour
    (if (pair? pending)
        pending
        (append (sort (filter visible (hash-keys halls)) <)
                (sort (for*/list ([units (in-list (list own enemy))]
                                  [tag (in-hash-keys units)]
                                  #:when (and (not (hash-has-key? halls tag)) (visible tag)))
                        tag) <))))
  (when (null? tour) (hash-remove! CTRL-TOUR-TAGS ctrl))
  (and (pair? tour)
       (let* ([tag (car tour)] [u (visible tag)]
              [x (exact->inexact (hash-ref u 'x))]
              [y (exact->inexact (hash-ref u 'y))])
         (hash-set! CTRL-TOUR-TAGS ctrl
                    (for/list ([other (in-list (cdr tour))]
                               #:do [(define v (visible other))]
                               #:when v
                               #:when (or (hash-has-key? halls other)
                                          (> (abs (- (hash-ref v 'x) x)) (/ FAIRPLAY-VIEWPORT-WIDTH 2))
                                          (> (abs (- (hash-ref v 'y) y)) (/ FAIRPLAY-VIEWPORT-HEIGHT 2))))
                      other))
         (move-free-camera! (attention-controller-cam-sched ctrl) frame x y
                            (if (hash-has-key? halls tag) 'town-hall 'field)))))

(define (step-human-attention-controller!
         ctrl fp frame intents [explicit-cam-bids '()]
         #:auto-sweep-cg1-exclude-tags [excluded #f])
  (cond
    [(current-free-camera?)
     (define sched (attention-controller-cam-sched ctrl))
     (define sb (attention-controller-sel-batcher ctrl))
     (define prof (attention-controller-profile ctrl))
     (define own (and (frame-perception? fp) (frame-perception-ally-by-tag fp)))
     (define (available? tag)
       (or (not own)
           (let ([u (hash-ref own tag #f)])
             (and u (not (hash-ref u 'in-transit? #f))))))
     (define admitted
       (for/list ([it (in-list intents)]
                  #:unless (enemy-base-mineral-drill-exploit? fp it)
                  #:do [(define tags (filter available? (intent-cmd-unit-tags it)))]
                  #:when (pair? tags))
         (struct-copy intent-cmd it [unit-tags tags])))
     (define cam (and own (step-free-tour! ctrl fp frame)))
     (define cmds (step-selection-batcher! sb prof fp frame admitted))
     (finish-step! ctrl frame cam cmds (wire-cmds->emitted-cmd-sigs cmds)
                   (camera-scheduler-cam-x sched) (camera-scheduler-cam-y sched)
                   #t intents explicit-cam-bids '() '() '())]
    [else (step-human-camera! ctrl fp frame intents explicit-cam-bids excluded)]))

(define (step-human-camera! ctrl fp frame intents explicit-cam-bids auto-sweep-cg1-exclude-tags)
  (define prof (attention-controller-profile ctrl))
  (define sched (attention-controller-cam-sched ctrl))
  (define sb (attention-controller-sel-batcher ctrl))
  (define routine-dwell (fairplay-profile-min-routine-dwell-loops prof))

  ;; 1. Sync legal on-screen control groups at pre-step camera when fixated
  (define pre-bound-cnt (selection-batcher-bound-tag-count sb))
  (define cam-x0 (camera-scheduler-cam-x sched))
  (define cam-y0 (camera-scheduler-cam-y sched))
  (define fix0? (camera-scheduler-fixation-ready? sched prof frame))
  (selection-batcher-sync-onscreen-groups!
   sb fp cam-x0 cam-y0 fix0?
   #:auto-sweep-cg1-exclude-tags auto-sweep-cg1-exclude-tags)

  ;; Determine whether FramePerception has live unit map populated for strict CG 4..8 checks
  (define fp-live-units?
    (and (frame-perception? fp)
         (hash? (frame-perception-ally-by-tag fp))
         (> (hash-count (frame-perception-ally-by-tag fp)) 0))) ; physics: >0 live allied units

  (define (larva-at-cg4-hatchery? tags)
    (and fp-live-units?
         (pair? tags)
         (let* ([cgs-ht (selection-batcher-control-groups-hash sb)]
                [cg4-tags (hash-ref cgs-ht 4 '())] ; governor-param: CG 4 TownHalls
                [ally-bt (frame-perception-ally-by-tag fp)])
           (and (pair? cg4-tags)
                (for/and ([lt (in-list tags)])
                  (define u (hash-ref ally-bt lt #f))
                  (and (hash? u)
                       (eq? (hash-ref u 'type (hash-ref u 'unit-type #f)) 'larva)
                       (let-values ([(lx ly lok?) (fp-rec-xy u)])
                         (and lok?
                              (for/or ([htag (in-list cg4-tags)])
                                (define hu (hash-ref ally-bt htag #f))
                                (define-values (hx hy hok?) (fp-rec-xy hu))
                                (and hok?
                                     (<= (fairplay-dist2d lx ly hx hy) 7.5))))))))))) ; physics: SC2 Hatchery larva spawn ring radius

  ;; 2. Synthesize camera bids from viewport-requiring intents + unbound structures/producers + base tour
  (define staged-xfer-ht (ctrl-staged-xfer-ht ctrl))
  (define previous-workers (hash-ref CTRL-WORKER-WAITS ctrl #hasheqv()))
  (define current-workers (make-hasheqv))
  (hash-set! CTRL-WORKER-WAITS ctrl current-workers)
  (for ([k (in-list (hash-keys staged-xfer-ht))])
    (unless (worker-staged-for-xfer? staged-xfer-ht k frame)
      (hash-remove! staged-xfer-ht k)))
  ;; A builder and the placement point may require two different visits.
  ;; Bind the worker at the source before requesting the placement view.
  (define pre-bound
    (for*/seteqv ([tags (in-hash-values (selection-batcher-control-groups-hash sb))]
                  [t (in-list tags)]) t))
  (define (source-visit it ax ay)
    (and fp-live-units?
         (or (set-member? construction-abilities (intent-cmd-ability-id it))
             ;; Resuming a halted structure also needs a selected builder.
             (and (eq? (intent-cmd-source it) 'macro-build)
                  (= (intent-cmd-ability-id it) 1) ; physics: SMART
                  (eq? (intent-cmd-target-kind it) 'unit))
             (= (intent-cmd-ability-id it) 3678)) ; physics: land a lifted building
         (for/or ([t (in-list (intent-cmd-unit-tags it))]
                  #:unless (set-member? pre-bound t))
           (define u (hash-ref (frame-perception-ally-by-tag fp) t #f))
           (define-values (x y ok?) (fp-rec-xy u))
           (define slot
             (case (fp-rec-sym u)
               [(scv probe drone) 9] ; governor-param: worker hotkey
               [(barracks-flying) 5] ; governor-param: infantry production
               [(factory-flying) 6] ; governor-param: vehicle production
               [(starport-flying) 7] ; governor-param: air production
               [(command-center-flying orbital-command-flying) 4] ; governor-param: town halls
               [else #f]))
           (and ok? slot
                (cond
                  ;; A visible placement can still leave the unbound builder
                  ;; beyond the screen edge. Ask for the source in that case.
                  [(in-fairplay-viewport? ax ay x y 23.0 15.0) ; physics: co-screen actor and target
                   (and (in-fairplay-viewport? cam-x0 cam-y0 ax ay)
                        (not (in-fairplay-viewport? cam-x0 cam-y0 x y 23.0 15.0)) ; physics: selectable inset
                        (cons x y))]
                  [(and fix0? (in-fairplay-viewport? cam-x0 cam-y0 x y 23.0 15.0)) ; physics: viewport inset
                   (selection-batcher-bind-group! sb slot (list t) #:append? #t)
                   #f]
                  [else (cons x y)])))))
  ;; A retreat or another local fight waiting for the camera gets first
  ;; use of expiring inputs. Otherwise travel while the budget recovers.
  (define gather-frame
    (if (or (for/or ([it (in-list intents)]) (eq? (intent-cmd-source it) 'urgent-retreat))
            (for/or ([bid (in-list explicit-cam-bids)])
              (and (field-camera-bid? bid) (camera-bid-urgent-crisis? bid)
                   (not (in-fairplay-viewport? cam-x0 cam-y0
                                               (camera-bid-focus-x bid) (camera-bid-focus-y bid))))))
        frame
        (+ frame (fairplay-profile-post-jump-fixation-loops prof))))
  (define requests '())
  (define intent-bids
    (for/fold ([acc '()]) ([it (in-list intents)])
      (define loc (effective-intent-locality it))
      (cond
        [(enemy-base-mineral-drill-exploit? fp it) acc]
        [(eq? loc 'viewport-screen)
         (define-values (ax0 ay0 has-xy0?)
           (resolve-intent-viewport-anchor fp it cam-x0 cam-y0))
         (define source (and has-xy0? (source-visit it ax0 ay0)))
         (define-values (ax ay has-xy?)
           (cond [source (values (car source) (cdr source) #t)]
                 [has-xy0?
                  (resolve-harvest-camera-bid-xy fp fp-live-units? pre-bound it ax0 ay0)]
                 [else (values ax0 ay0 #f)]))
         (if has-xy?
             (let* ([prio (intent-cmd-priority it)]
                    [raw-reg (intent-cmd-squad-or-group-id it)]
                    [src (intent-cmd-source it)]
                    [ab-id (intent-cmd-ability-id it)]
                    [is-expand-ab? (memv ab-id '(318 880 1152))] ; physics: CC 318, Nexus 880, Hatchery 1152
                    [is-remote-th-cast?
                     (or (= ab-id 3757) ; physics: EFFECT_MASSRECALL_NEXUS targets remote army disc
                         (memq raw-reg '(strategic-recall orbital-scan enemy-scan)))]
                    [is-per-base-macro-ab?
                     (and (not is-remote-th-cast?)
                          (or (memv ab-id '(171 251 255 3690 3755 4126)) ; physics: MULE 171, Inject 251, SupplyDrop 255, RallyWorkers 3690, Chrono 3755, EnergyRecharge 4126
                              (eq? src 'macro-rally)
                              (and (eq? src 'macro-ability)
                                   (or (memq raw-reg '(default base-macro))
                                       (let ([s (symbol->string raw-reg)])
                                         (and (>= (string-length s) 11) ; governor-param: "base-macro-" prefix length
                                              (string=? (substring s 0 11) "base-macro-")))))))] ; governor-param: per-base macro prefix
                    [reg (cond
                           [(eq? src 'macro-warp) 'base-warp]
                           [(or (= ab-id 3757) (eq? raw-reg 'strategic-recall)) ; physics: EFFECT_MASSRECALL_NEXUS camera region
                            'strategic-recall]
                           [(memq raw-reg '(orbital-scan enemy-scan))
                            raw-reg]
                           [(or (eq? raw-reg 'base-expand)
                                (and (eq? src 'macro-build)
                                     is-expand-ab?
                                     (memq raw-reg '(default base-expand))))
                            'base-expand]
                           [(or (memq src '(macro-build macro-build-gas macro-addon macro-swap-addon))
                                (memq raw-reg '(base-build base-build-gas remote-build)))
                            (if (> (fairplay-dist2d ax ay cam-x0 cam-y0) 24.0) ; physics: > 24.0t beyond active screen marks remote/proxy build
                                'remote-build
                                (if (eq? raw-reg 'base-build-gas) 'base-build-gas 'base-build))]
                           [is-per-base-macro-ab?
                            (resolve-per-base-macro-region fp ax ay raw-reg)]
                           [(and (eq? src 'macro-sat)
                                 (or (eq? raw-reg 'default)
                                     (not (and (= ax ax0) (= ay ay0)))))
                            (resolve-per-base-econ-region fp ax ay raw-reg)]
                           [else raw-reg])]
                    [bid-sal
                     (if (and (or is-per-base-macro-ab? (eq? src 'macro-sat))
                              (<= prio 1)) ; governor-param: P0/P1 macro ability & urgent base-evac priority
                         (max PER-BASE-MACRO-ABILITY-SALIENCE (priority->camera-salience prio))
                         (priority->camera-salience prio))]
                    [bid-dwell
                     (cond
                       [(and (or is-per-base-macro-ab? (eq? src 'macro-sat))
                             (<= prio 1)) ; governor-param: 8f fast per-base macro & urgent econ glance
                        PER-BASE-MACRO-ABILITY-DWELL-LOOPS]
                       [(= prio 0) ; governor-param: emergency P0 crisis glance dwell
                        EMERGENCY-CRISIS-GLANCE-DWELL-LOOPS]
                       [else routine-dwell])])
               (define delayed
                 (and fp-live-units?
                      (delayed-worker-visit fp staged-xfer-ht previous-workers current-workers frame it ax ay)))
               ;; A source visit can still bind distant workers. Only
               ;; defer a destination visit. Keep tracking the request.
               (define make-bid
                 (cond
                   [(and (eq? src 'macro-sat) (positive? prio)
                         (harvest-gather-intent? it)
                         (not (in-fairplay-viewport? cam-x0 cam-y0 ax ay))
                         (in-fairplay-viewport? ax ay ax0 ay0)
                         (not (selection-batcher-can-order-at? sb prof gather-frame (intent-cmd-unit-tags it))))
                    budget-wait-bid]
                   [else (or delayed camera-bid)]))
               (cons (make-bid reg ax ay bid-sal
                               (= prio 0) ; governor-param: P0 urgent crisis flag
                               bid-dwell)
                     acc))
             acc)]
        [(and (eq? loc 'minimap-coarse) fp-live-units?
              (not (for/or ([t (in-list (intent-cmd-unit-tags it))])
                     (set-member? pre-bound t))))
         ;; A minimap click needs the actor in view only for selection.
         ;; Keep the destination offscreen and let the normal scheduler
         ;; decide when this group can be picked up.
         (define actor
           (for/or ([t (in-list (intent-cmd-unit-tags it))])
             (define u (hash-ref (frame-perception-ally-by-tag fp) t #f))
             (define-values (x y ok?) (fp-rec-xy u))
             (and ok? (cons x y))))
         (if (and actor (not (and fix0? (in-fairplay-viewport? cam-x0 cam-y0 (car actor) (cdr actor)))))
             (let ([tags (intent-cmd-unit-tags it)])
               ;; Retain only a selection that one camera visit can make.
               ;; Scattered wings already compete for separate visits.
               (when (and (eq? (intent-cmd-source it) 'tactical-squad)
                          (for/and ([t (in-list tags)])
                            (define-values (x y ok?)
                              (fp-rec-xy (hash-ref (frame-perception-ally-by-tag fp) t #f)))
                            (and ok? (in-fairplay-viewport? (car actor) (cdr actor) x y))))
                 (set! requests (cons (car tags) requests)))
               (cons (camera-bid (intent-cmd-squad-or-group-id it) (car actor) (cdr actor)
                                 (priority->camera-salience (intent-cmd-priority it))
                                 (zero? (intent-cmd-priority it)) routine-dwell) acc))
             acc)]
        [else acc])))

  (define macro-sync-bids
    (synthesize-unbound-macro-sync-bids
     sb fp cam-x0 cam-y0 fix0? fp-live-units? larva-at-cg4-hatchery? intents
     (attention-feedback-spm-rolling-60s (attention-controller-last-feedback ctrl))))
  ;; Squad orders are intermittent. Keep the selection request between
  ;; orders, following each actor until seen or bound. Never replay a
  ;; destination from an earlier step.
  (define waiting (hash-ref CTRL-PENDING-SELECTIONS ctrl '()))
  (define pending
    (if fp-live-units? (remove-duplicates (append waiting (reverse requests)) eqv?) '()))
  (define selection-xy #f)
  (define remaining
    (for/list ([t (in-list pending)]
               #:unless (set-member? pre-bound t)
               #:do [(define-values (x y ok?)
                       (fp-rec-xy (hash-ref (frame-perception-ally-by-tag fp) t #f)))]
               #:when (and ok? (not (and fix0? (in-fairplay-viewport? cam-x0 cam-y0 x y)))))
      (unless selection-xy (set! selection-xy (cons x y)))
      t))
  (hash-set! CTRL-PENDING-SELECTIONS ctrl remaining)
  (define unbound-sync-bids
    (if (and selection-xy (null? macro-sync-bids))
        (list (camera-bid 'unbound-macro-sync (car selection-xy) (cdr selection-xy)
                          UNBOUND-MACRO-SYNC-SALIENCE #f UNBOUND-MACRO-SYNC-MIN-DWELL-LOOPS))
        macro-sync-bids))

  ;; A guard at home can already receive minimap orders while its
  ;; reinforcement is still unselectable. Use the squad's existing
  ;; camera visit to pick up that unit. The usual fixation, binding
  ;; and order checks still apply after the jump.
  (define defense-source
    (and fp-live-units?
         (for/or ([it (in-list intents)])
           (and (eq? (intent-cmd-squad-or-group-id it) 'home-defense)
                (= (intent-cmd-ability-id it) 23) ; sc2-constant: attack
                (not (intent-cmd-queue? it))
                (eq? (effective-intent-locality it) 'minimap-coarse)
                (for/or ([t (in-list (intent-cmd-unit-tags it))]) (set-member? pre-bound t))
                (for/or ([t (in-list (intent-cmd-unit-tags it))]
                         #:unless (set-member? pre-bound t))
                  (define-values (x y ok?)
                    (fp-rec-xy (hash-ref (frame-perception-ally-by-tag fp) t #f)))
                  (and ok? (not (and fix0? (in-fairplay-viewport? cam-x0 cam-y0 x y)))
                       (cons x y)))))))
  (define defense-bids
    (if defense-source
        (for/list ([bid (in-list explicit-cam-bids)])
          (if (and (eq? (camera-bid-region-id bid) 'home-defense)
                   (camera-bid-urgent-crisis? bid)
                   (not (field-camera-bid? bid)))
              (struct-copy camera-bid bid [focus-x (car defense-source)] [focus-y (cdr defense-source)])
              bid))
        explicit-cam-bids))
  (define normalized-explicit-bids
    (let-values ([(pbind-bids other-bids)
                  (partition (lambda (b)
                               (and (camera-bid? b)
                                    (eq? (camera-bid-region-id b) 'producer-bind-glance)))
                             defense-bids)])
      (cond
        [(null? pbind-bids) defense-bids]
        [else
         (define sorted-pb (sort pbind-bids > #:key camera-bid-salience))
         (define b0 (car sorted-pb))
         (define pb-pts
           (append (map (lambda (b) (cons (camera-bid-focus-x b) (camera-bid-focus-y b))) sorted-pb)
                   (map (lambda (b) (cons (camera-bid-focus-x b) (camera-bid-focus-y b))) unbound-sync-bids)))
         (define pb-onscreen-fix?
           (and (not fix0?)
                (ormap (lambda (pt) (in-fairplay-viewport? cam-x0 cam-y0 (car pt) (cdr pt))) pb-pts)))
         (define pb-xy
           (cond
             [pb-onscreen-fix? (cons cam-x0 cam-y0)]
             [(and (= (length sorted-pb) 1) ; physics: single explicit producer-bind bid aligns to full cluster centroid
                   (pair? unbound-sync-bids)
                   (<= (fairplay-dist2d (camera-bid-focus-x b0)
                                        (camera-bid-focus-y b0)
                                        (camera-bid-focus-x (car unbound-sync-bids))
                                        (camera-bid-focus-y (car unbound-sync-bids)))
                       UNBOUND-SYNC-CLUSTER-RADIUS-TILES))
              (cons (camera-bid-focus-x (car unbound-sync-bids))
                    (camera-bid-focus-y (car unbound-sync-bids)))]
             [else
              (cluster-unbound-sync-centroid
               (cons (camera-bid-focus-x b0) (camera-bid-focus-y b0))
               pb-pts)]))
         (define pb-sal
           (max UNBOUND-PRODUCER-SYNC-SALIENCE
                (apply max (map camera-bid-salience sorted-pb))))
         (define pb-crisis? (ormap camera-bid-urgent-crisis? sorted-pb))
         (define pb-dwell (apply min (map camera-bid-min-dwell-loops sorted-pb)))
         (cons (camera-bid 'producer-bind-glance (car pb-xy) (cdr pb-xy) pb-sal pb-crisis? pb-dwell)
               other-bids)])))

  (define tour-bids
    (synthesize-base-tour-bids sched (extract-owned-base-tour-targets fp) frame routine-dwell))

  (define last-th-dying?
    (and (frame-perception? fp)
         (list? (frame-perception-ally-ths fp))
         (= (length (frame-perception-ally-ths fp)) 1) ; physics: single surviving TownHall
         (or (fp-enemy-near-th-14? fp)
             (let* ([th0 (car (frame-perception-ally-ths fp))]
                    [u0 (if (fp-entry? th0) (fp-entry-unit th0) th0)]
                    [hp0 (and (hash? u0) (or (hash-ref u0 'hp #f) (hash-ref u0 'health #f)))]
                    [mhp0 (and (hash? u0) (or (hash-ref u0 'max-hp #f) (hash-ref u0 'hp-max #f) (hash-ref u0 'health-max #f)))])
               (and (real? hp0) (real? mhp0) (> hp0 0.0) (> mhp0 0.0)
                    (< hp0 (* 0.65 mhp0)) ; physics: <65% HP critically damaged sole surviving TownHall
                    (fp-enemy-near-th-26? fp))))))

  ;; The destination may be on the minimap. The workers still need to
  ;; be selectable here. A camera request alone is not a pending order.
  ;; At expiry only a fresh, affordable minimap route merits a final
  ;; selection. Check every group so a repeat cannot hide the next split.
  (define (ready-evacuation? it)
    (and fix0?
         (not (in-fairplay-viewport? cam-x0 cam-y0 (intent-cmd-target-x it) (intent-cmd-target-y it)))
         (selection-batcher-minimap-ready? sb (intent-cmd-squad-or-group-id it) prof frame)
         (selection-batcher-can-order-at? sb prof frame (intent-cmd-unit-tags it))))
  (define evacuation-pending?
    (and fp-live-units? (eq? (camera-scheduler-focused-region-id sched) 'raid-evac)
         (for/or ([it (in-list intents)])
           (and (eq? (intent-cmd-source it) 'macro-scout)
                (eqv? (intent-cmd-ability-id it) 16)
                (let ([group (intent-cmd-squad-or-group-id it)])
                  (and (symbol? group) (regexp-match? #rx"^raid-evac-" (symbol->string group))))
                (pair? (intent-cmd-unit-tags it))
                (for/and ([tag (in-list (intent-cmd-unit-tags it))])
                  (define-values (x y ok?)
                    (fp-rec-xy (hash-ref (frame-perception-ally-by-tag fp) tag #f)))
                  (and ok? (in-fairplay-viewport? cam-x0 cam-y0 x y)))
                (or (positive? (camera-scheduler-dwell-remaining-loops sched frame))
                    (ready-evacuation? it))))))

  ;; 3. Advance camera scheduler (at most 1 camera move; >= 12t jump resets 4f fixation!)
  (define wire-cam
    (step-camera-scheduler! sched prof frame
                            (append normalized-explicit-bids intent-bids unbound-sync-bids tour-bids)
                            #:viewport-orders intent-bids
                            #:evacuation-pending? evacuation-pending?
                            #:last-townhall-dying? last-th-dying?))

  ;; 4. Re-read post-camera state (if a >= 12t jump just fired, fix-now? is #f for 4 loops!).
  ;;    When `wire-cam` is non-#f (including < 12t smooth local edge-pans), SC2_x64 stamps
  ;;    same-tick ECmd at obs+1 and ECameraUpdate at obs+2, so the server viewport at obs+1 is
  ;;    still anchored at pre-step `(cam-x0, cam-y0)`!
  (define cam-x (camera-scheduler-cam-x sched))
  (define cam-y (camera-scheduler-cam-y sched))
  (define eff-cam-x (if wire-cam cam-x0 cam-x))
  (define eff-cam-y (if wire-cam cam-y0 cam-y))
  (define fix-now?
    (and (camera-scheduler-fixation-ready? sched prof frame)
         (or (not wire-cam) fix0?)))
  (when fix-now?
    (selection-batcher-sync-onscreen-groups!
     sb fp eff-cam-x eff-cam-y #t
     #:auto-sweep-cg1-exclude-tags auto-sweep-cg1-exclude-tags))

  (define post-cgs-ht (selection-batcher-control-groups-hash sb))
  (define post-bound-tags-set
    (for/fold ([s (seteqv)]) ([(_idx ts) (in-hash post-cgs-ht)])
      (for/fold ([s2 s]) ([t (in-list ts)])
        (set-add s2 t))))
  (define post-bound-combat-tags-set
    (for/fold ([s (seteqv)]) ([cg-idx (in-list '(0 1 2 3 6 7 9))]) ; governor-param: combat/caster/detector/scout CGs
      (for/fold ([s2 s]) ([t (in-list (hash-ref post-cgs-ht cg-idx '()))])
        (set-add s2 t))))
  (define post-ally-bt
    (and fp-live-units? (frame-perception-ally-by-tag fp)))
  (define (fp-phantom-in-transit-tag? t)
    (and fp-live-units?
         (let* ([e (hash-ref post-ally-bt t #f)]
                [u (cond [(fp-entry? e) (fp-entry-unit e)] [(hash? e) e] [else #f])])
           (and (hash? u) (eq? (hash-ref u 'in-transit? #f) #t)))))
  ;; The target determines where to click. It never grants selection of
  ;; the actor. Bound groups may be mixed, with a type selected by Tab.
  (define (in-command-view? t)
    (and fix-now?
         (let-values ([(x y ok?) (fp-rec-xy (hash-ref post-ally-bt t #f))])
           (and ok? (in-fairplay-viewport? eff-cam-x eff-cam-y x y 23.0 15.0))))) ; physics: viewport inset
  (define (selectable? t)
    (or (not fp-live-units?)
        (and (not (fp-phantom-in-transit-tag? t))
             (or (set-member? post-bound-tags-set t) (in-command-view? t)))))
  (define (global-selectable? t)
    (or (selectable? t)
        ;; Larva can be selected via a bound Hatchery.
        (and (not (fp-phantom-in-transit-tag? t))
             (larva-at-cg4-hatchery? (list t)))))

  ;; 5. Gate every intent by strict locality across ALL priorities (P0..P4)
  (define locality-admitted '())
  ;; Reserve one route start per group this step. The command budget and
  ;; deduplication can still drop it before it reaches the wire.
  (define pending-minimap (make-hasheq))
  (define admitted-shift-queue-by-grp (make-hasheq))
  (define onscreen-sat-by-base (make-hasheq))
  (define onscreen-sat-base-order-rev '())
  (define offscreen-withheld 0) ; physics: 0 initial withheld count

  (for ([it (in-list intents)])
    (unless (enemy-base-mineral-drill-exploit? fp it)
      (define loc (effective-intent-locality it))
      (case loc
        [(global-hotkey)
         ;; Partition producer/morph tags into admissible-tags (bound in CG 0..9, Larva at a CG 4
         ;; Hatchery/Lair/Hive, or inside the fixated 24x18 viewport) and unbound-offscreen-tags so a
         ;; single newly finished unbound facility or rallied unit never poisons the bound batch!
         (define tags (intent-cmd-unit-tags it))
         (define-values (admissible-tags unbound-offscreen-tags)
           (partition global-selectable? tags))
         (when (pair? admissible-tags)
           (set! locality-admitted
                 (cons (if (null? unbound-offscreen-tags)
                           it
                           (struct-copy intent-cmd it [unit-tags admissible-tags]))
                       locality-admitted)))
         (when (pair? unbound-offscreen-tags)
           (set! offscreen-withheld (add1 offscreen-withheld)))]

        [(minimap-coarse)
         (define is-rally-workers-pt? (= (intent-cmd-ability-id it) 3690)) ; physics: 3690 RALLY_WORKERS
         (define-values (mc-tags mc-withheld)
           (partition selectable? (intent-cmd-unit-tags it)))
         (when (pair? mc-withheld)
           (set! offscreen-withheld (add1 offscreen-withheld)))
         (when (pair? mc-tags)
           (define it-mc
             (if (null? mc-withheld) it (struct-copy intent-cmd it [unit-tags mc-tags])))
           (define tx (intent-cmd-target-x it-mc))
           (define ty (intent-cmd-target-y it-mc))
           (define mc-grp
             (if (and is-rally-workers-pt?
                      (memq (intent-cmd-squad-or-group-id it-mc) '(default base-macro cg-macro-th)))
                 (string->symbol (format "rally-th-~a" (car mc-tags)))
                 (intent-cmd-squad-or-group-id it-mc)))
           (define is-urgent-retreat-it?
             (and (or (memq (intent-cmd-source it-mc) '(urgent-retreat disengage-retreat))
                      (memq (intent-cmd-squad-or-group-id it-mc) '(urgent-retreat disengage-retreat)))
                  (for/or ([t (in-list mc-tags)])
                    (set-member? post-bound-combat-tags-set t))))
           (define is-shift-queue-route-it?
             (and (intent-cmd-queue? it-mc)
                  (memq mc-grp '(recon-scout watchtower-scout worker-scout harass-prong harass-prong-a harass-prong-b))))
           (cond
             ;; On-screen & fixated: execute at full viewport precision
             [(and fix-now? (in-fairplay-viewport? eff-cam-x eff-cam-y tx ty))
              (set! locality-admitted (cons it-mc locality-admitted))]
             ;; Off-screen (or during post-jump fixation): coarse 3.0t minimap click
             ;; (>= 45f routine, >= 16f urgent retreat on bound combat CGs, or shift-queued route follow-up)
             [(if (hash-has-key? pending-minimap mc-grp)
                  is-shift-queue-route-it?
                  (selection-batcher-minimap-ready? sb mc-grp prof frame
                                                    #:urgent-retreat? is-urgent-retreat-it?
                                                    #:shift-queue-followup? is-shift-queue-route-it?))
              (define qx (fairplay-minimap-coordinate tx))
              (define qy (fairplay-minimap-coordinate ty))
              (define click
                (struct-copy intent-cmd it-mc [target-x qx] [target-y qy] [allow-2box-split? #f]))
              (if is-shift-queue-route-it?
                  (hash-update! admitted-shift-queue-by-grp mc-grp
                                (lambda (prev) (cons (vector (intent-cmd-ability-id it-mc) qx qy mc-tags) prev))
                                '())
                  (hash-set! pending-minimap mc-grp click))
              (set! locality-admitted (cons click locality-admitted))]
             [else
              (void)]))]

        [(viewport-screen)
         (define-values (ax ay has-xy?)
           (resolve-intent-viewport-anchor fp it eff-cam-x eff-cam-y))
         (define is-gather-it? (harvest-gather-intent? it))
         (define in-vp?
           (and fix-now?
                has-xy?
                (in-fairplay-viewport? cam-x0 cam-y0 ax ay) ; physics: SC2 stamps ECmd at pre-pan cam-x0/cam-y0 (obs+1 before obs+2 ECameraUpdate)
                (if (and (not is-gather-it?)
                         (eq? (intent-cmd-target-kind it) 'unit)
                         (> (intent-cmd-target-unit-tag it) 0))
                    (in-fairplay-viewport? eff-cam-x eff-cam-y ax ay FAIRPLAY-VIEWPORT-WIDTH 16.0) ; physics: 24x16 playable combat unit-click viewport excluding HUD bevel
                    (in-fairplay-viewport? eff-cam-x eff-cam-y ax ay))))
         (define-values (vp-tags vp-actor-withheld)
           (partition selectable? (intent-cmd-unit-tags it)))
         ;; A remote gather needs the same source selection whether it
         ;; comes from saturation or a tactical mineral walk. Otherwise
         ;; the camera keeps visiting the unbound workers indefinitely.
         (define stage-xfer-tags
           (if (and (not in-vp?)
                    is-gather-it?
                    fp-live-units?
                    fix-now?
                    has-xy?
                    (> frame 0) ; physics: >0 loop guard against frame-0 worker splits
                    (not (intent-cmd-queue? it)))
               (filter
                (lambda (t)
                  (and (not (fp-phantom-in-transit-tag? t))
                       (not (set-member? post-bound-tags-set t))
                       (let ([e (hash-ref post-ally-bt t #f)])
                         (and (memq (fp-rec-sym e) '(scv probe drone))
                              (let-values ([(ux uy uok?) (fp-rec-xy e)])
                                (and uok?
                                     (in-fairplay-viewport? eff-cam-x eff-cam-y ux uy 23.0 15.0) ; physics: 23x15 on-screen source worker inset
                                     (or (> (abs (- ux ax)) 22.0) (> (abs (- uy ay)) 14.0)))))))) ; physics: cross-screen transfer span
                (intent-cmd-unit-tags it))
               '()))
         (cond
           [(pair? stage-xfer-tags)
            (set! offscreen-withheld (add1 offscreen-withheld))
            ;; This source visit selects the workers before the camera
            ;; travels to the mineral line. Preserve existing scout tags.
            (selection-batcher-bind-group! sb 9 stage-xfer-tags #:append? #t) ; governor-param: worker hotkey
            (for ([st (in-list stage-xfer-tags)])
              (hash-set! staged-xfer-ht st frame))]
           [(not in-vp?)
            ;; NEVER execute off-screen or before 4-frame visual fixation completes!
            (set! offscreen-withheld (add1 offscreen-withheld))]
           [(null? vp-tags)
            ;; Off-screen unbound OrbitalCommand / Nexus actor cannot cast 399 / 3757 without CG 4 bind!
            (set! offscreen-withheld (add1 offscreen-withheld))]
           [(and (eq? (intent-cmd-source it) 'macro-sat)
                 (not (intent-cmd-queue? it)))
            ;; Stage unqueued on-screen saturation intents per base so same-base batches coalesce
            ;; BEFORE checking >= 48-loop `selection-batcher-base-sat-ready?`!
            (when (pair? vp-actor-withheld)
              (set! offscreen-withheld (add1 offscreen-withheld)))
            (define it-vp
              (if (null? vp-actor-withheld) it (struct-copy intent-cmd it [unit-tags vp-tags])))
            (define grp (intent-cmd-squad-or-group-id it-vp))
            (unless (hash-has-key? onscreen-sat-by-base grp)
              (set! onscreen-sat-base-order-rev (cons grp onscreen-sat-base-order-rev)))
            (hash-update! onscreen-sat-by-base grp (lambda (prev) (cons it-vp prev)) '())]
           [else
            (when (pair? vp-actor-withheld)
              (set! offscreen-withheld (add1 offscreen-withheld)))
            (define it-vp
              (if (null? vp-actor-withheld) it (struct-copy intent-cmd it [unit-tags vp-tags])))
            (set! locality-admitted (cons it-vp locality-admitted))])])))

  ;; 5b. Coalesce same-base `'macro-sat` intents and admit up to 2 coalesced batches
  ;;     (e.g. mineral transfer/idle + gas refill/pull) per fixated base visit!
  (define admitted-sat-by-base (make-hasheq))
  (for ([grp (in-list (reverse onscreen-sat-base-order-rev))])
    (when (selection-batcher-base-sat-ready? sb grp frame)
      (define coalesced-sat
        (coalesce-base-sat-intents (reverse (hash-ref onscreen-sat-by-base grp '()))
                                   current-workers))
      (define visit-batches
        (take coalesced-sat (min MAX-COALESCED-SAT-BATCHES-PER-VISIT (length coalesced-sat))))
      (when (pair? visit-batches)
        (hash-set! admitted-sat-by-base grp visit-batches)
        (for ([sat-it (in-list visit-batches)])
          (set! locality-admitted (cons sat-it locality-admitted))))))

  (set-attention-controller-offscreen-queued-count!
   ctrl (+ (attention-controller-offscreen-queued-count ctrl) offscreen-withheld))

  ;; 6. Coalesce into squad/box batches & enforce rolling 60s APM/EPM + 5s burst caps
  (define pre-budget-deferred (selection-batcher-budget-deferred sb))
  (define wire-cmds
    (step-selection-batcher! sb prof fp frame (reverse locality-admitted)
                             #:in-view? (and fp-live-units? in-command-view?)))
  (define step-budget-deferred?
    (> (selection-batcher-budget-deferred sb) pre-budget-deferred))
  (define newly-bound-onscreen?
    (> (selection-batcher-bound-tag-count sb) pre-bound-cnt))
  (define emitted-onscreen-cmd?
    (for/or ([cmd (in-list wire-cmds)])
      (and (fairplay-unit-cmd? cmd)
           (let ([ab-id (fairplay-unit-cmd-ability-id cmd)]
                 [tk (fairplay-unit-cmd-target-kind cmd)])
             (or (eq? (classify-ability-locality ab-id tk) 'viewport-screen)
                 (and (eq? tk 'point)
                      (in-fairplay-viewport? eff-cam-x eff-cam-y
                                             (fairplay-unit-cmd-target-x cmd)
                                             (fairplay-unit-cmd-target-y cmd))))))))
  (define has-deferred-onscreen-viewport-it?
    (and step-budget-deferred?
         (for/or ([it (in-list locality-admitted)])
           (eq? (effective-intent-locality it) 'viewport-screen))))
  (camera-scheduler-notify-screen-status!
   sched frame
   #:fixated? (and fix-now? (not wire-cam))
   #:has-pending-onscreen-work? (or (and wire-cam #t) has-deferred-onscreen-viewport-it?)
   #:did-onscreen-work? (or newly-bound-onscreen? emitted-onscreen-cmd?))
  (define emitted-sigs (wire-cmds->emitted-cmd-sigs wire-cmds))
  (for ([cmd (in-list wire-cmds)]
        #:when (and (fairplay-unit-cmd? cmd)
                    (or (memv (fairplay-unit-cmd-ability-id cmd) air-defense-build-ids)
                        (memv (fairplay-unit-cmd-ability-id cmd) '(166 295 298 1183 3666))))) ; physics: SC2 HARVEST_GATHER ability IDs
    (for ([utag (in-list (fairplay-unit-cmd-unit-tags cmd))])
      (hash-remove! current-workers utag)
      (hash-remove! staged-xfer-ht utag)))

  ;; 6b. Mark `base-sat` 48f cadence used ONLY for bases whose coalesced saturation
  ;;     batch actually emitted >= 1 wire unit command!
  (for ([(grp visit-batches) (in-hash admitted-sat-by-base)])
    (when (for*/or ([sat-it (in-list visit-batches)]
                    [ab-id (in-value (intent-cmd-ability-id sat-it))]
                    [utag (in-list (intent-cmd-unit-tags sat-it))])
            (hash-ref emitted-sigs (cons utag ab-id) #f))
      (selection-batcher-mark-base-sat-used! sb grp frame)))

  ;; Commit before counting queued waypoints. A partial selection counts,
  ;; but a competing target or a queued order for the same tag does not.
  (unless (hash-empty? pending-minimap)
    (define clicks
      (for*/hash ([cmd (in-list wire-cmds)]
                  #:when (eq? (fairplay-unit-cmd-target-kind cmd) 'point)
                  [tag (in-list (fairplay-unit-cmd-unit-tags cmd))])
        (values (list tag (fairplay-unit-cmd-ability-id cmd) (fairplay-unit-cmd-queue? cmd)
                      (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd))
                #t)))
    (for ([(grp it) (in-hash pending-minimap)])
      (define (sent? tag)
        (hash-ref clicks
                  (list tag (intent-cmd-ability-id it) (intent-cmd-queue? it)
                        (intent-cmd-target-x it) (intent-cmd-target-y it))
                  #f))
      (when (ormap sent? (intent-cmd-unit-tags it))
        ;; Keep departing builders selectable during a simultaneous home
        ;; defense. Only append workers actually sent from the current view.
        (when (and fp-live-units? (eq? (intent-cmd-source it) 'macro-build)
                   (= (intent-cmd-ability-id it) 16)) ; physics: MOVE
          (define builders
            (for/list ([tag (in-list (intent-cmd-unit-tags it))]
                       #:when (and (sent? tag)
                                   (not (set-member? post-bound-tags-set tag))
                                   (in-command-view? tag)
                                   (memq (fp-rec-sym (hash-ref post-ally-bt tag #f)) '(scv drone probe))))
              tag))
          (when (pair? builders)
            (selection-batcher-bind-group! sb 9 builders #:append? #t))) ; governor-param: worker hotkey
        (selection-batcher-mark-minimap-used! sb grp frame))))

  ;; 6c. Increment shift-queue minimap burst counter ONLY for distinct queued waypoints
  ;;     that actually emitted a wire command (deduped <= 3.5t duplicates consume 0 slots!).
  (for ([(grp sq-recs) (in-hash admitted-shift-queue-by-grp)])
    (for ([cmd (in-list wire-cmds)]
          #:when (and (fairplay-unit-cmd? cmd)
                      (fairplay-unit-cmd-queue? cmd)
                      (eq? (fairplay-unit-cmd-target-kind cmd) 'point)
                      (ormap (lambda (rec)
                               (and (= (fairplay-unit-cmd-ability-id cmd) (vector-ref rec 0))
                                    (<= (fairplay-dist2d (fairplay-unit-cmd-target-x cmd)
                                                         (fairplay-unit-cmd-target-y cmd)
                                                         (vector-ref rec 1)
                                                         (vector-ref rec 2))
                                        0.5) ; physics: <= 0.5t exact quantized minimap point match
                                    (ormap (lambda (t) (memv t (vector-ref rec 3)))
                                           (fairplay-unit-cmd-unit-tags cmd))))
                             sq-recs)))
      (selection-batcher-mark-minimap-queue-used! sb grp frame)))

  (finish-step! ctrl frame wire-cam wire-cmds emitted-sigs eff-cam-x eff-cam-y fix-now?
                intents normalized-explicit-bids intent-bids unbound-sync-bids tour-bids))

(define (finish-step! ctrl frame wire-cam wire-cmds emitted-sigs eff-cam-x eff-cam-y fix-now?
                      intents normalized-explicit-bids intent-bids unbound-sync-bids tour-bids)
  (define prof (attention-controller-profile ctrl))
  (define sched (attention-controller-cam-sched ctrl))
  (define sb (attention-controller-sel-batcher ctrl))
  (define fb (build-feedback-snapshot prof sched sb frame))
  (define tel
    (build-telemetry-snapshot sched sb (attention-controller-offscreen-queued-count ctrl)))
  (set-attention-controller-last-feedback! ctrl fb)
  (set-attention-controller-last-telemetry! ctrl tel)

  (define res (fairplay-step-result wire-cam wire-cmds fb tel))
  (hash-set! STEP-RESULT-EMITTED-SIGS-HT res emitted-sigs)
  (hash-set! CTRL-LAST-EMITTED-SIGS-HT ctrl emitted-sigs)
  (define observe (current-attention-observer))
  (when observe
    (observe frame eff-cam-x eff-cam-y fix-now? intents
             normalized-explicit-bids intent-bids unbound-sync-bids tour-bids res))
  res)

;; =============================================================================
;; 5. Optional Layer-1 Typed Wire Action Bridge (Zero sc2-protobuf-ws.rkt Import)
;; =============================================================================

(define (fairplay-unit-cmd->typed-wire cmd)
  (define ab-id (fairplay-unit-cmd-ability-id cmd))
  (define raw-tags (fairplay-unit-cmd-unit-tags cmd))
  (define q? (fairplay-unit-cmd-queue? cmd))
  (cond
    [(= ab-id 1766)
     (and (= (length raw-tags) 2)
          (let ([ta (make-unit-tag (car raw-tags))]
                [tb (make-unit-tag (cadr raw-tags))])
            (and ta tb (make-wire-cmd-archon ta tb q?))))]
    [else
     (define tags (make-non-empty-unit-tags raw-tags))
     (and tags
          (case (fairplay-unit-cmd-target-kind cmd)
            [(none)
             (define nab (lookup-no-target-ability ab-id))
             (and nab (WireCmdNone nab tags q?))]
            [(point)
             (define pab (lookup-point-target-ability ab-id))
             (define pt (make-world-point2d (fairplay-unit-cmd-target-x cmd)
                                            (fairplay-unit-cmd-target-y cmd)))
             (and pab pt (WireCmdPoint pab tags pt q?))]
            [(unit)
             (define uab (lookup-unit-target-ability ab-id))
             (define ut (make-unit-tag (fairplay-unit-cmd-target-unit-tag cmd)))
             (and uab ut (make-wire-cmd-unit uab tags ut q?))]
            [else #f]))]))

(define (fairplay-step-result->typed-wire-actions res)
  (define cam (fairplay-step-result-wire-camera-action res))
  (define cam-list
    (if (fairplay-camera-move? cam)
        (let* ([pt (make-world-point2d (fairplay-camera-move-cam-x cam)
                                       (fairplay-camera-move-cam-y cam))]
               [z (or (fairplay-camera-move-z cam) 0.0)]
               [wcam (and pt (make-wire-camera-move pt z))])
          (if wcam (list wcam) '()))
        '()))
  (define unit-list
    (filter values (map fairplay-unit-cmd->typed-wire
                        (fairplay-step-result-wire-unit-commands res))))
  (append cam-list unit-list))
