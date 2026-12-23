//! Version C playbook IDs and rotation order from builds/registry.rkt.

use super::CheeseBook;
use crate::economy::WorkerRace::{self, Protoss, Terran, Zerg};

const LING_BANE: CheeseBook = CheeseBook::new("zvz-13-12-ling-bane", Zerg, Zerg);
const SPINE: CheeseBook = CheeseBook::new("zvz-12pool-proxy-spine", Zerg, Zerg);
const SPEEDLING_RAVAGER: CheeseBook =
    CheeseBook::new("zvp-19d-speedling-roach-ravager", Zerg, Protoss);
pub(super) const LING_FLOOD: CheeseBook = CheeseBook::new("zvp-12pool-ling-flood", Zerg, Protoss);
const RAVAGER_BUST: CheeseBook = CheeseBook::new("zvt-26d-roach-ravager-bust", Zerg, Terran);
const QUEEN_NYDUS: CheeseBook = CheeseBook::new("zvt-42d-queen-ling-nydus", Zerg, Terran);
const CYCLONE: CheeseBook = CheeseBook::new("tvp-1base-2gas-cyclone", Terran, Protoss);
const MARAUDER: CheeseBook = CheeseBook::new("tvp-proxy-2rax-marauder", Terran, Protoss);
const TANK_BUNKER: CheeseBook = CheeseBook::new("tvt-1base-111-tank-bunker", Terran, Terran);
const REAPER: CheeseBook = CheeseBook::new("tvt-proxy-2rax-reaper", Terran, Terran);
const BANSHEE: CheeseBook = CheeseBook::new("tvz-reaper-fe-hellion-banshee", Terran, Zerg);
const BUNKER_RUSH: CheeseBook = CheeseBook::new("tvz-proxy-2rax-bunker", Terran, Zerg);
const CHARGELOT_PRISM: CheeseBook = CheeseBook::new("pvz-32p-8gate-chargelot-prism", Protoss, Zerg);
const PVZ_CANNON: CheeseBook = CheeseBook::new("pvz-cannon-rush", Protoss, Zerg);
const VOID_RAY: CheeseBook = CheeseBook::new("pvt-proxy-stargate-voidray", Protoss, Terran);
const FOUR_GATE: CheeseBook = CheeseBook::new("pvt-proxy-4gate-zealot-stalker", Protoss, Terran);
const IMMORTAL: CheeseBook = CheeseBook::new("pvp-proxy-robo-immortal", Protoss, Protoss);
const PVP_CANNON: CheeseBook = CheeseBook::new("pvp-cannon-rush", Protoss, Protoss);

const ALL: [CheeseBook; 18] = [
    LING_BANE,
    SPINE,
    SPEEDLING_RAVAGER,
    LING_FLOOD,
    RAVAGER_BUST,
    QUEEN_NYDUS,
    CYCLONE,
    MARAUDER,
    TANK_BUNKER,
    REAPER,
    BANSHEE,
    BUNKER_RUSH,
    CHARGELOT_PRISM,
    PVZ_CANNON,
    VOID_RAY,
    FOUR_GATE,
    IMMORTAL,
    PVP_CANNON,
];

pub(super) fn lookup(id: &str) -> Option<CheeseBook> {
    ALL.into_iter()
        .find(|book| id.eq_ignore_ascii_case(book.id()))
}

pub(super) fn rotate(
    race: WorkerRace,
    enemy: Option<WorkerRace>,
    started_random: bool,
    seed: u64,
) -> CheeseBook {
    let Some(enemy) = enemy else {
        return match race {
            Zerg => LING_BANE,
            Terran => REAPER,
            Protoss => CHARGELOT_PRISM,
        };
    };
    let (pool, reverse_for_random) = match (race, enemy) {
        (Zerg, Zerg) => ([LING_BANE, SPINE], true),
        (Zerg, Protoss) => ([SPEEDLING_RAVAGER, LING_FLOOD], true),
        (Zerg, Terran) => ([RAVAGER_BUST, QUEEN_NYDUS], false),
        (Terran, Protoss) => ([CYCLONE, MARAUDER], false),
        (Terran, Terran) => ([TANK_BUNKER, REAPER], false),
        (Terran, Zerg) => ([BANSHEE, BUNKER_RUSH], false),
        (Protoss, Zerg) => ([CHARGELOT_PRISM, PVZ_CANNON], true),
        // Both cohorts intentionally use the PvZ timing as their second PvT book.
        (Protoss, Terran) => ([VOID_RAY, CHARGELOT_PRISM], false),
        (Protoss, Protoss) => ([IMMORTAL, PVP_CANNON], true),
    };
    let index = (seed % 2) as usize;
    if started_random && reverse_for_random {
        pool[1 - index]
    } else {
        pool[index]
    }
}
