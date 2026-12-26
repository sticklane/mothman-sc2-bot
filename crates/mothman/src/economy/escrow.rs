//! Protect the cost due at each deadline. The physical bank, producer
//! claims and receipts stay in ResourceLedger.
use super::Resources;

/// A schedule of higher-priority purchases for one observation.
/// Order costs by deadline and pass total expected income from now until
/// each deadline. Income can release a hold. It never increases the bank.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Escrow {
    minerals: u64,
    gas: u64,
    floor: Resources,
}

impl Escrow {
    pub fn minerals(amount: u32) -> Self {
        Self::now(Resources {
            minerals: amount,
            ..Resources::default()
        })
    }

    pub fn now(cost: Resources) -> Self {
        Self::default().then(cost, 0, 0)
    }

    #[must_use]
    pub fn then(mut self, cost: Resources, minerals_by_then: u32, gas_by_then: u32) -> Self {
        // Each prefix must be affordable after the optional purchase.
        // A later receipt cannot retroactively pay an earlier bill.
        let hold = |total: &mut u64, amount: u32, income: u32, floor: &mut u32| {
            *total += u64::from(amount);
            let gap = total.saturating_sub(u64::from(income));
            *floor = (*floor).max(u32::try_from(gap).unwrap_or(u32::MAX));
        };
        hold(
            &mut self.minerals,
            cost.minerals,
            minerals_by_then,
            &mut self.floor.minerals,
        );
        hold(&mut self.gas, cost.gas, gas_by_then, &mut self.floor.gas);
        self.floor.supply_halves = self.floor.supply_halves.saturating_add(cost.supply_halves);
        self
    }

    /// The minimum observed balance to set aside for this schedule.
    pub fn required(self) -> Resources {
        self.floor
    }

    pub fn surplus(self, bank: Resources) -> Resources {
        Resources {
            minerals: bank.minerals.saturating_sub(self.floor.minerals),
            gas: bank.gas.saturating_sub(self.floor.gas),
            supply_halves: bank.supply_halves.saturating_sub(self.floor.supply_halves),
        }
    }

    pub fn permits(self, bank: Resources, purchase: Resources) -> bool {
        self.surplus(bank).affordable_count(purchase, 1) == 1
    }
}
