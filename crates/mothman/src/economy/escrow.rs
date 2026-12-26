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

#[cfg(test)]
mod tests {
    use super::*;

    fn resources(minerals: u32, gas: u32, supply_halves: u32) -> Resources {
        Resources {
            minerals,
            gas,
            supply_halves,
        }
    }

    fn minimum_cash(
        income: &[Resources],
        bills: &[(usize, Resources)],
        amount: fn(Resources) -> u32,
    ) -> u32 {
        let total = bills.iter().map(|&(_, price)| amount(price)).sum();
        (0..=total)
            .find(|&cash| {
                let mut balance = i64::from(cash);
                for (tick, &receipt) in income.iter().enumerate() {
                    balance += i64::from(amount(receipt));
                    for &(_, price) in bills.iter().filter(|&&(due, _)| due == tick) {
                        balance -= i64::from(amount(price));
                    }
                    if balance < 0 {
                        return false;
                    }
                }
                true
            })
            .unwrap()
    }

    #[test]
    fn staggered_reservations_match_cash_flow_when_income_and_deadlines_shift() {
        let zero = Resources::default();
        let income_streams = [
            [
                zero,
                resources(2, 1, 0),
                resources(2, 1, 0),
                resources(2, 1, 0),
                resources(2, 1, 0),
                resources(2, 1, 0),
                resources(2, 1, 0),
            ],
            [
                zero,
                resources(2, 0, 0),
                zero,
                zero,
                resources(6, 0, 0),
                resources(2, 4, 0),
                resources(2, 2, 0),
            ],
            [zero; 7],
        ];
        for income in income_streams {
            for middle_due in 2..=4 {
                for last_due in 4..=6 {
                    let bills = [
                        (0, resources(3, 0, 2)),
                        (middle_due, resources(5, 3, 1)),
                        (last_due, resources(4, 3, 2)),
                    ];
                    let mut plan = Escrow::default();
                    for &(due, price) in &bills {
                        let minerals = income[..=due].iter().map(|receipt| receipt.minerals).sum();
                        let gas = income[..=due].iter().map(|receipt| receipt.gas).sum();
                        plan = plan.then(price, minerals, gas);
                    }
                    let required = resources(
                        minimum_cash(&income, &bills, |r| r.minerals),
                        minimum_cash(&income, &bills, |r| r.gas),
                        minimum_cash(&income, &bills, |r| r.supply_halves),
                    );
                    assert_eq!(plan.required(), required, "{bills:?} with {income:?}");
                }
            }
        }
    }
}
