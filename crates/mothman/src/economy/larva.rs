//! Zerg worker planning after build-order spending. The caller resolves the
//! posture, flow projection, and any stronger all-in or anti-air limits.
use super::WorkerPriority;

#[derive(Clone, Copy, Debug)]
pub struct LarvaGoals {
    pub worker: f64,
    pub army: f64,
    /// Projected worker and army weights, when the flow solver ran.
    pub flow: Option<(f64, f64)>,
}

impl LarvaGoals {
    /// goal-larva-worker-fraction in lib/neural/goal-cortex.rkt.
    pub fn worker_fraction(self) -> Option<f64> {
        if ![self.worker, self.army]
            .into_iter()
            .all(|x| x.is_finite() && (0.0..=1.0).contains(&x))
        {
            return None;
        }
        let w = (self.worker - 0.12).max(0.);
        let a = self.army * self.army * (0.04 + 1.80 * self.army);
        let head = if w + a <= 1e-6 {
            0.
        } else {
            (w / (w + a) * (w / 0.25).min(1.)).clamp(0., 1.)
        };
        let share = match self.flow {
            None => head,
            Some((x, y)) if x >= 0. && y >= 0. && (x + y).is_finite() => x / (x + y).max(1e-6),
            _ => return None,
        };
        Some((0.60 * head + 0.40 * share).clamp(0., 1.))
    }
}

#[derive(Clone, Copy, Debug)]
pub struct DroneAllocation {
    pub workers: u32,
    pub early_survival_deficit: bool,
    pub ally_value: f64,
    pub survival_value_floor: f64,
    pub ally_supply: f64,
    pub safe_supply: f64,
}

const MINERAL_LINE: u32 = 16;

/// Worker production counts eggs. This separate experimental gate protects
/// a mineral line of live workers before diverting a replacement order.
pub fn mineral_line_staffed(completed: u32) -> bool {
    completed >= MINERAL_LINE
}

/// Only the first pass has a quota. Top-off uses whatever remains in
/// the ledger after combat. Never apply the affordable fraction twice.
pub fn guard_larva(capped: bool, deficit: bool, below: bool, saturated: bool) -> bool {
    capped && deficit && below && saturated
}

/// Experimental opt-in substitution for an early survival deficit. The
/// standing army must be below safe supply, the first-pass quota must have
/// denied an otherwise affordable Drone, and a guard batch must be fundable now.
pub fn replace_drone_with_guard(
    deficit: bool,
    below: bool,
    denied: bool,
    affordable: bool,
    staffed: bool,
) -> bool {
    staffed && deficit && below && denied && affordable
}

impl DroneAllocation {
    /// Survival branch from worker-and-expand-governor.rkt. Outside
    /// this branch the caller supplies the applicable economic share.
    pub fn survival_share(self, raw: f64) -> Option<f64> {
        if !(0.0..=1.0).contains(&raw)
            || ![
                self.ally_value,
                self.survival_value_floor,
                self.ally_supply,
                self.safe_supply,
            ]
            .into_iter()
            .all(|v| v.is_finite() && v >= 0.)
        {
            return None;
        }
        if !self.early_survival_deficit || self.workers < MINERAL_LINE {
            return Some(raw);
        }
        let ratio = self.ally_value / self.survival_value_floor.max(1.);
        Some(if ratio < 0.35 && self.workers >= 20 {
            0.
        } else if ratio < 0.70 {
            raw.min(0.25)
        } else {
            raw.min(0.35)
        })
    }

    pub fn priority(self, fraction: f64, quota: Option<u32>) -> WorkerPriority {
        if guard_larva(
            quota.is_some(),
            self.early_survival_deficit,
            self.ally_supply < self.safe_supply,
            self.workers >= MINERAL_LINE,
        ) {
            WorkerPriority::AffordableLarvaShare {
                quota: quota.unwrap_or(0),
                worker_fraction: fraction,
            }
        } else {
            quota.map_or(WorkerPriority::Normal, WorkerPriority::AtMost)
        }
    }
}

/// Base quota in counter-comp-solver.rkt, before other production
/// reservations. This uses the open physical slots, not affordability.
pub fn drone_quota(open: u32, share: f64) -> u32 {
    if !(0.0..=1.0).contains(&share) {
        return 0;
    }
    let raw = (0.5 + f64::from(open) * share).floor() as u32;
    if open >= 2 && share >= 0.30 {
        raw.max(1)
    } else {
        raw
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn guard_substitution_requires_a_live_workforce_and_fundable_defense() {
        assert!(replace_drone_with_guard(
            true,
            true,
            true,
            true,
            mineral_line_staffed(16)
        ));
        assert!(!replace_drone_with_guard(
            true,
            true,
            true,
            true,
            mineral_line_staffed(15)
        ));
        for args in [
            (false, true, true, true),
            (true, false, true, true),
            (true, true, false, true),
            (true, true, true, false),
        ] {
            let (deficit, below, denied, affordable) = args;
            assert!(!replace_drone_with_guard(
                deficit, below, denied, affordable, true
            ));
        }
    }

    #[test]
    fn split_only_on_first_pass_and_strictly_below_floor() {
        let mut plan = DroneAllocation {
            workers: 20,
            early_survival_deficit: true,
            ally_value: 349.,
            survival_value_floor: 1000.,
            ally_supply: 3.,
            safe_supply: 6.,
        };
        assert_eq!(plan.survival_share(0.9), Some(0.));
        plan.ally_value = 350.;
        assert_eq!(plan.survival_share(0.9), Some(0.25));
        plan.ally_value = 700.;
        assert_eq!(plan.survival_share(0.9), Some(0.35));
        assert!(matches!(
            plan.priority(0.35, Some(2)),
            WorkerPriority::AffordableLarvaShare { .. }
        ));
        assert!(matches!(plan.priority(0.35, None), WorkerPriority::Normal));
        plan.ally_supply = 6.;
        assert!(matches!(
            plan.priority(0.35, Some(2)),
            WorkerPriority::AtMost(2)
        ));
        assert_eq!(drone_quota(2, 0.25), 1);
        assert_eq!(drone_quota(1, 0.49), 0);
        assert_eq!(drone_quota(1, 0.5), 1);
        assert_eq!(drone_quota(9, f64::NAN), 0);
    }
}
