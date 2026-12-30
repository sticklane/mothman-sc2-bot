//! Per-unit order ownership. The scheduler submits funded intents in priority
//! order. A new observation supplies current protection and resets claims.
use std::collections::HashMap;

/// Army regrouping may interrupt only our own route, never a local fight.
pub fn can_recall(idle: bool, outbound: bool, engaged: bool, capable: bool) -> bool {
    (idle || outbound) && capable && !engaged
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
}
