//! Replay-relative positions are a drill specification. We place them on
//! open terrain and require a fresh player-visible roster before scoring.
use mothman::{
    economy::WorkerRace,
    transport::game::Spawn,
    world::{MapInfo, World},
};
use serde::{Deserialize, Serialize};

#[derive(Serialize, Deserialize, Clone)]
pub struct Formation {
    key: String,
    tick: u32,
    side: u32,
    patch: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    matchup: Option<String>,
    units: Vec<(u32, u32, i32, i32)>,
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
        if self.key.is_empty()
            || self.patch.is_empty()
            || !(1..=2).contains(&self.side)
            || self.units.len() > 10
        {
            return Err("invalid replay metadata or formation size");
        }
        let mut counts = [0; 2];
        for &(owner, kind, dx, dy) in &self.units {
            if !(1..=2).contains(&owner)
                || kind == 0
                || dx.unsigned_abs() > 12
                || dy.unsigned_abs() > 12
            {
                return Err("invalid owner, unit type or formation offset");
            }
            counts[owner as usize - 1] += 1;
        }
        if counts.iter().any(|n| !(1..=5).contains(n)) {
            return Err("expected one to five units per side");
        }
        Ok(counts)
    }

    fn translated(&self, x: f32, y: f32) -> Vec<Spawn> {
        self.units
            .iter()
            .map(|&(owner, kind, dx, dy)| Spawn {
                kind,
                owner,
                x: x + dx as f32,
                y: y + dy as f32,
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
                    let units = spec.translated(x, y);
                    if !units.iter().all(|u| {
                        (-1..=1).all(|dx| {
                            (-1..=1).all(|dy| map.pathable(u.x + dx as f32, u.y + dy as f32))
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
            units: vec![(1, 48, 0, 0), (1, 49, -8, 0)],
        };
        assert!(f.counts().is_err());
        f.units.push((2, 53, 5, -2));
        assert_eq!(f.counts(), Ok([2, 1]));
        let units = f.translated(50., 80.);
        assert_eq!((units[1].x, units[2].y), (42., 78.));
        for bad in [
            (0, 48, 0, 0),
            (3, 48, 0, 0),
            (1, 0, 0, 0),
            (1, 48, i32::MIN, 0),
        ] {
            f.units[0] = bad;
            assert!(f.counts().is_err());
        }
    }
}
