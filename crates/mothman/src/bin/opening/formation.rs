//! Replay-relative positions are a drill specification. We place them on
//! open terrain and require a fresh player-visible roster before scoring.
use mothman::{
    economy::WorkerRace,
    transport::game::Spawn,
    world::{MapInfo, UnitData, World},
};
use serde::{Deserialize, Serialize};

// Keep integer tracker tiles and fractional contact coordinates distinct
// when echoing a fixture for the paired study's exact identity check.
#[derive(Serialize, Deserialize, Clone, Copy)]
#[serde(untagged)]
enum Offset {
    Tile(i32),
    Contact(f64),
}
impl Offset {
    fn value(self) -> f64 {
        match self {
            Self::Tile(n) => f64::from(n),
            Self::Contact(x) => x,
        }
    }
}

#[derive(Serialize, Deserialize, Clone)]
pub struct Formation {
    key: String,
    tick: u32,
    side: u32,
    patch: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    matchup: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    contact: Option<serde_json::Map<String, serde_json::Value>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub structure_vitals: Option<[u32; 2]>,
    units: Vec<(u32, u32, Offset, Offset)>,
}

impl Formation {
    fn validate_race(&self, race: WorkerRace) -> Result<(), &'static str> {
        let [own, b'v', b'P' | b'T' | b'Z'] = self.matchup.as_deref().unwrap_or("TvT").as_bytes()
        else {
            return Err("invalid fixture matchup");
        };
        let actual = match race {
            WorkerRace::Protoss => b'P',
            WorkerRace::Terran => b'T',
            WorkerRace::Zerg => b'Z',
        };
        if *own != actual {
            return Err("formation side disagrees with player race");
        }
        Ok(())
    }

    pub fn counts(&self) -> Result<[u32; 2], &'static str> {
        let limit = if self.contact.is_some() { 64 } else { 5 };
        if self.key.is_empty()
            || self.patch.is_empty()
            || !(1..=2).contains(&self.side)
            || self.units.len() > 2 * limit as usize
        {
            return Err("invalid replay metadata or formation size");
        }
        let mut counts = [0; 2];
        for &(owner, kind, dx, dy) in &self.units {
            if !(1..=2).contains(&owner)
                || kind == 0
                || !(-12.0..=12.0).contains(&dx.value())
                || !(-12.0..=12.0).contains(&dy.value())
            {
                return Err("invalid owner, unit type or formation offset");
            }
            counts[owner as usize - 1] += 1;
        }
        if counts.iter().any(|n| !(1..=limit).contains(n)) {
            return Err("formation has an empty or oversized side");
        }
        Ok(counts)
    }

    fn translated(&self, x: f32, y: f32) -> Vec<Spawn> {
        self.units
            .iter()
            .map(|&(owner, kind, dx, dy)| Spawn {
                kind,
                owner,
                x: x + dx.value() as f32,
                y: y + dy.value() as f32,
                count: 1,
            })
            .collect()
    }
}

pub struct Site {
    pub center: (f32, f32),
    pub spawns: Vec<Spawn>,
}

pub struct Scenario {
    pub formation: Option<Formation>,
    pub gap: u32,
    pub forces: [u32; 2],
}

impl Scenario {
    pub fn layout(
        &self,
        map: &MapInfo,
        world: &World,
        data: &UnitData,
        race: WorkerRace,
        n: usize,
    ) -> Result<Vec<Site>, &'static str> {
        if let Some(f) = &self.formation {
            f.validate_race(race)?;
        }
        if n == 0 {
            return Ok(vec![]);
        }
        let mut avoid = map.start_locations.clone();
        avoid.extend(world.allies.values().map(|u| (u.x, u.y)));
        let mut sites = vec![];
        for y in 8..map.height.saturating_sub(8) {
            for x in 8..map.width.saturating_sub(8) {
                let (x, y) = (x as f32 + 0.5, y as f32 + 0.5);
                if avoid
                    .iter()
                    .any(|&(a, b)| (x - a).powi(2) + (y - b).powi(2) < 40.0 * 40.0)
                    || !(-6..=6)
                        .all(|dx| (-3..=3).all(|dy| map.pathable(x + dx as f32, y + dy as f32)))
                {
                    continue;
                }
                let spawns = if let Some(spec) = &self.formation {
                    let mut units = spec.translated(x, y);
                    // SC2 displaces a building if nearby mobile units already occupy its footprint.
                    let structure =
                        |s: &Spawn| data.units.get(&s.kind).is_some_and(|k| k.structure);
                    units.sort_by_key(|s| !structure(s));
                    if units.iter().filter(|s| structure(s)).any(|s| {
                        !(-2..=2).all(|dx| {
                            (-2..=2).all(|dy| map.buildable(s.x + dx as f32, s.y + dy as f32))
                        }) || world
                            .neutral
                            .values()
                            .any(|u| (u.x - s.x).hypot(u.y - s.y) < 10.)
                    }) {
                        continue;
                    }
                    // Two pathable spawn sites can lie on opposite sides of
                    // a cliff. Avoid introducing high ground into a fixture
                    // that only records relative positions.
                    let level = map.elevation(x, y);
                    if !units.iter().all(|u| {
                        if map.elevation(u.x, u.y) != level {
                            return false;
                        }
                        (-1..=1).all(|dx| {
                            (-1..=1).all(|dy| map.pathable(u.x + dx as f32, u.y + dy as f32))
                        })
                    }) {
                        continue;
                    }
                    // Even when both endpoints are level, a strip of
                    // unbuildable terrain between them can obstruct vision.
                    // Use the same open footprint for both policies. SC2
                    // must still expose the entire roster after spawning.
                    let bounds = units.iter().fold((x, x, y, y), |(l, r, b, t), u| {
                        (l.min(u.x), r.max(u.x), b.min(u.y), t.max(u.y))
                    });
                    if !(bounds.0.floor() as i32..=bounds.1.floor() as i32).all(|i| {
                        (bounds.2.floor() as i32..=bounds.3.floor() as i32).all(|j| {
                            let (sx, sy) = (i as f32 + 0.5, j as f32 + 0.5);
                            map.pathable(sx, sy)
                                && map.buildable(sx, sy)
                                && map.elevation(sx, sy) == level
                        })
                    }) {
                        continue;
                    }
                    units
                } else {
                    let kind = match race {
                        WorkerRace::Terran => 48,
                        WorkerRace::Protoss => 311,
                        WorkerRace::Zerg => 107,
                    };
                    vec![
                        Spawn {
                            kind,
                            owner: 1,
                            x: x - 2.,
                            y,
                            count: self.forces[0],
                        },
                        Spawn {
                            kind: 49,
                            owner: 2,
                            x: x - 2. + self.gap as f32,
                            y,
                            count: self.forces[1],
                        },
                    ]
                };
                sites.push(Site {
                    center: (x, y),
                    spawns,
                });
                avoid.push((x, y));
                if sites.len() == n {
                    return Ok(sites);
                }
            }
        }
        Err("insufficient separated lanes")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn fixture_side_matches_player_race() {
        let mut f: Formation =
            serde_json::from_str(r#"{"key":"k","tick":1,"side":1,"patch":"p","units":[]}"#)
                .unwrap();
        assert!(f.validate_race(WorkerRace::Terran).is_ok());
        assert!(f.validate_race(WorkerRace::Zerg).is_err());
        f.matchup = Some("ZvP".into());
        assert!(f.validate_race(WorkerRace::Zerg).is_ok());
        assert!(f.validate_race(WorkerRace::Protoss).is_err());
        f.matchup = Some("ZvX".into());
        assert!(f.validate_race(WorkerRace::Zerg).is_err());
    }

    #[test]
    fn translation_retains_geometry_and_rejects_missing_side_or_bad_owner() {
        let mut f = Formation {
            key: "local".into(),
            tick: 100,
            side: 2,
            patch: "test".into(),
            matchup: None,
            contact: None,
            structure_vitals: None,
            units: vec![
                (1, 48, Offset::Tile(0), Offset::Tile(0)),
                (1, 49, Offset::Tile(-8), Offset::Tile(0)),
            ],
        };
        assert!(f.counts().is_err());
        f.units.push((2, 53, Offset::Tile(5), Offset::Tile(-2)));
        assert_eq!(f.counts(), Ok([2, 1]));
        let units = f.translated(50., 80.);
        assert_eq!((units[1].x, units[2].y), (42., 78.));
        for bad in [
            (0, 48, 0, 0),
            (3, 48, 0, 0),
            (1, 0, 0, 0),
            (1, 48, i32::MIN, 0),
        ] {
            f.units[0] = (bad.0, bad.1, Offset::Tile(bad.2), Offset::Tile(bad.3));
            assert!(f.counts().is_err());
        }
    }

    #[test]
    fn fractional_contacts_keep_identity_and_support_larger_forces() {
        let units: Vec<_> = (0..66)
            .map(|i| serde_json::json!([if i < 64 { 1 } else { 2 }, 48, -0.4375, 0.0]))
            .collect();
        let original = serde_json::json!({"key":"k","tick":2,"side":1,"patch":"p","units":units,"contact":{"radius":9.5}});
        let mut f: Formation = serde_json::from_value(original.clone()).unwrap();
        assert_eq!(f.counts(), Ok([64, 2]));
        assert_eq!(serde_json::to_value(&f).unwrap(), original);
        assert_eq!(f.translated(10., 5.)[0].x, 9.5625);
        f.units[64].0 = 1;
        assert!(f.counts().is_err());
        f.units.truncate(12);
        f.units[6..].iter_mut().for_each(|u| u.0 = 2);
        f.contact = None;
        assert!(f.counts().is_err());
    }
}
