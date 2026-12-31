//! Per-unit order ownership. The scheduler submits funded intents in priority
//! order. A new observation supplies current protection and resets claims.
use std::collections::HashMap;

/// Army regrouping may interrupt only our own route, never a local fight.
pub fn can_recall(idle: bool, outbound: bool, engaged: bool, capable: bool) -> bool {
    (idle || outbound) && capable && !engaged
}

/// Bounded retreat-regroup hysteresis between `ProCombat` and `Operations`:
/// once `ProCombat` disengages an outnumbered unit, `Operations` guides it back to
/// `rally_hub` instead of immediately clobbering it with `ATTACK opp_home`, unless
/// the hold window expired, home is under attack, or the unit already reached `rally_hub`.
pub fn retreat_hysteresis_active(
    tick: u32,
    hold_until: u32,
    home_under_attack: bool,
    at_rally_hub: bool,
) -> bool {
    tick < hold_until && !home_under_attack && !at_rally_hub
}

/// Force-ratio-aware post-5:00 wave staging threshold (in supply): replaces permanent
/// 4-supply trickle-attacking with waves scaled to observed enemy army and `OpsPointer`
/// `reinforce_mode` (`0 = STREAM`, `1 = BATCH_HOLD`, `2 = DIVERT_HOME`).
/// Returns `0.0` at near-max supply (`>= 184`) so maxed armies never stall.
pub fn wave_muster_supply(
    observed_enemy_supply: f32,
    forward_supply: f32,
    food_used: u32,
    reinforce_mode: u8,
) -> f32 {
    if food_used >= 184 {
        return 0.0;
    }
    let enemy = if observed_enemy_supply.is_finite() {
        observed_enemy_supply.clamp(0.0, 200.0)
    } else {
        0.0
    };
    let fwd = if forward_supply.is_finite() {
        forward_supply.clamp(0.0, 200.0)
    } else {
        0.0
    };
    let enemy_scaled = (enemy * 0.90).clamp(16.0, 72.0);
    match reinforce_mode {
        1 => enemy_scaled.max(20.0),
        2 => enemy_scaled.max(24.0),
        _ => {
            if fwd >= 20.0 && fwd >= enemy * 0.85 {
                12.0
            } else {
                enemy_scaled
            }
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Intent {
    Routine,
    /// A coordinated transfer to a threatened site supersedes routine pursuit.
    Reinforce,
    /// Resource-reserved production. Uses ordinary order ownership and no APM.
    Production,
    /// The tactical controller found a new safe route or an immediate hazard.
    Escape,
    /// The controller confirmed readiness and reach against this target.
    ReadyShot,
    Queue,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Decision {
    NoBudget,
    Claimed,
    ContinueRecovery,
    Append,
    Issue,
}

impl Intent {
    pub fn protects_recovery(self) -> bool {
        matches!(self, Self::Routine | Self::Reinforce | Self::Production)
    }

    pub fn metered(self) -> bool {
        self != Self::Production
    }
}

impl Decision {
    pub fn emits(self) -> bool {
        matches!(self, Self::Issue | Self::Append)
    }

    /// The admitted selection may be smaller than the submitted group.
    /// Acknowledgement updates the command history, never the observation.
    pub fn replaces(self, accepted: bool) -> bool {
        accepted && self == Self::Issue
    }
}

/// Keep a queued waypoint only when both owners allow this source and
/// no preceding waypoint has been lost to the budget.
pub fn can_append(primary_allows: bool, chain_allows: bool, blocked: bool) -> bool {
    primary_allows && chain_allows && !blocked
}

/// One decision per tag. A lower-priority proposal cannot replace an order
/// already admitted this frame, even when it would override an older order.
pub fn decide(intent: Intent, funded: bool, claimed: bool, recovering: bool) -> Decision {
    if !funded {
        Decision::NoBudget
    } else if intent == Intent::Queue {
        Decision::Append
    } else if claimed {
        Decision::Claimed
    } else if recovering && intent.protects_recovery() {
        Decision::ContinueRecovery
    } else {
        Decision::Issue
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OwnedDecision {
    NoBudget,
    Claimed { owner: u32 },
    ContinueRecovery,
    Append,
    Issue,
}

impl OwnedDecision {
    pub fn emits(self) -> bool {
        matches!(self, Self::Issue | Self::Append)
    }

    pub fn into_decision(self) -> Decision {
        match self {
            Self::NoBudget => Decision::NoBudget,
            Self::Claimed { .. } => Decision::Claimed,
            Self::ContinueRecovery => Decision::ContinueRecovery,
            Self::Append => Decision::Append,
            Self::Issue => Decision::Issue,
        }
    }
}

#[derive(Default)]
pub struct Frame {
    claimed: HashMap<u64, u32>,
}

impl Frame {
    /// Call once per distinct member of a proposed selection. Queue entries
    /// consume their own event budget but never claim the primary order.
    pub fn admit(&mut self, tag: u64, intent: Intent, funded: bool, recovering: bool) -> Decision {
        self.admit_with_owner(tag, 0, intent, funded, recovering)
            .into_decision()
    }

    /// Admit a tag for `source`, returning the owning controller when already claimed.
    /// Makes "claimed without an owner" unrepresentable at compile time.
    pub fn admit_with_owner(
        &mut self,
        tag: u64,
        source: u32,
        intent: Intent,
        funded: bool,
        recovering: bool,
    ) -> OwnedDecision {
        if !funded {
            return OwnedDecision::NoBudget;
        }
        if intent == Intent::Queue {
            return OwnedDecision::Append;
        }
        if let Some(&owner) = self.claimed.get(&tag) {
            return OwnedDecision::Claimed { owner };
        }
        if recovering && intent.protects_recovery() {
            return OwnedDecision::ContinueRecovery;
        }
        self.claimed.insert(tag, source);
        OwnedDecision::Issue
    }

    pub fn owner_of(&self, tag: u64) -> Option<u32> {
        self.claimed.get(&tag).copied()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use Decision::*;
    use Intent::*;

    #[test]
    fn mixed_squad_keeps_recovery_until_a_deliberate_interrupt() {
        let mut frame = Frame::default();
        assert_eq!(frame.admit(1, Routine, true, true), ContinueRecovery);
        assert_eq!(frame.admit(2, Routine, true, false), Issue);
        assert_eq!(frame.admit(1, Escape, true, true), Issue);
        assert_eq!(frame.admit(1, Routine, true, false), Claimed);
        assert_eq!(frame.admit(2, ReadyShot, true, false), Claimed);
        assert_eq!(Frame::default().admit(1, ReadyShot, true, true), Issue);
    }

    #[test]
    fn unpaid_queued_and_failed_orders_preserve_history() {
        let mut f = Frame::default();
        assert_eq!(f.admit(42, Escape, false, false), NoBudget);
        assert_eq!(f.admit(42, Queue, true, true), Append);
        assert!(!Append.replaces(true));
        assert_eq!(f.admit(42, Routine, true, false), Issue);
        assert!(!Issue.replaces(false));
        assert!(Issue.replaces(true));
        assert_eq!(f.admit(42, Queue, true, false), Append);
    }

    #[test]
    fn w20_wave_muster_supply_scales_to_090x_cap_72_and_checks_forward_parity() {
        assert!((wave_muster_supply(60.0, 0.0, 100, 0) - 54.0).abs() < 1e-4);
        assert!((wave_muster_supply(100.0, 0.0, 120, 0) - 72.0).abs() < 1e-4);
        // Forward force outnumbered (25 < 0.85 * 60 = 51): must NOT drop to 12.0 trickle.
        assert!((wave_muster_supply(60.0, 25.0, 120, 0) - 54.0).abs() < 1e-4);
        // Forward force at parity (36 >= 0.85 * 40 = 34): streams 12.0 reinforcement batches.
        assert!((wave_muster_supply(40.0, 36.0, 120, 0) - 12.0).abs() < 1e-4);
        // Near-max supply never stalls.
        assert_eq!(wave_muster_supply(100.0, 0.0, 184, 2), 0.0);
    }
}
