//! Diagnostic state comparison for local experiments within one binary.
use crate::world::World;
use std::{
    fmt::{self, Write},
    hash::{DefaultHasher, Hasher},
};

/// Debug output is used only between runs of the same frozen binary. Sort
/// map entries by tag and keep ordered observation fields verbatim.
pub fn digest(world: &World) -> String {
    struct Digest(DefaultHasher);

    impl Write for Digest {
        fn write_str(&mut self, value: &str) -> fmt::Result {
            self.0.write(value.as_bytes());
            Ok(())
        }
    }

    let World {
        tick,
        minerals,
        vespene,
        food_cap,
        food_used,
        allies,
        passengers,
        enemies,
        hidden_enemies,
        neutral,
        effects,
        dead_units,
        action_errors,
        placement_failures: _, // Derived from past receipts, outside this SC2 observation.
        wall: _,               // Derived from the initial terrain.
        playable: _,           // Derived from the initial map info.
        map_info: _,           // Derived from the initial map info.
        score,
        visibility_map,
        creep_map,
        upgrades,
    } = world;
    let mut digest = Digest(DefaultHasher::new());
    write!(
        digest,
        "{tick:?}{:?}",
        (minerals, vespene, food_cap, food_used)
    )
    .unwrap();
    if !passengers.is_empty() {
        let mut loads: Vec<_> = passengers.iter().collect();
        loads.sort_unstable_by_key(|(tag, _)| **tag);
        write!(digest, "{loads:?}").unwrap();
    }
    for units in [allies, enemies, hidden_enemies] {
        let mut entries: Vec<_> = units.iter().collect();
        entries.sort_unstable_by_key(|entry| *entry.0);
        write!(digest, "{entries:?}").unwrap();
    }
    // SC2 reassigns tags to remembered neutral objects outside vision.
    // Compare the full multiset of their other fields. Retain all tags in
    // actual commands and orders, and record neutral tag churn separately.
    let mut objects = neutral
        .values()
        .map(|u| {
            let mut sample = u.clone();
            sample.tag = 0;
            format!("{sample:?}")
        })
        .collect::<Vec<_>>();
    objects.sort_unstable();
    for object in objects {
        digest.0.write(object.as_bytes());
    }
    write!(
        digest,
        "{effects:?}{upgrades:?}{dead_units:?}{action_errors:?}{score:?}{visibility_map:?}{creep_map:?}",
    )
    .unwrap();
    format!("{:016x}", digest.0.finish())
}
