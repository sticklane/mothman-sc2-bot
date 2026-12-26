//! Spending before the next production or expansion commitment.

/// A forecast can release a hold, but cannot pay for a purchase today.
/// Apply separately to each resource. The ledger still checks actual slots.
pub fn can_spend_ahead(bank: u32, income: u32, committed: u32, price: u32) -> bool {
    use crate::economy::{Escrow, Resources};
    let cost = Resources {
        minerals: committed,
        ..Resources::default()
    };
    // The AnTT single-bill contract requires full funding even for a
    // zero-price probe. Check the hold explicitly for that case.
    let hold = Escrow::default().then(cost, income, 0).required();
    bank.checked_sub(price)
        .is_some_and(|left| left >= hold.minerals)
}

const EXPANSION_RESERVE_SECONDS: f64 = 12.0;

/// Scale the normal expansion reserve window as in `ledger-reserve-core!`.
/// The caller handles opening-book and survival reservations separately.
pub fn expansion_seconds(zerg: bool, activation: f64, flow: &[f64; 6], army_price: f64) -> f64 {
    let expand = flow[1];
    let army = flow[2];
    let combat_tech = army + flow[4] + flow[5];
    let army_price = if army_price < 0.0 { 0.0 } else { army_price };
    let scale = if activation < 0.25 && expand < 0.06 && combat_tech >= 0.68 {
        (0.25 + 3.50 * expand - 0.40 * army_price).clamp(if zerg { 0.62 } else { 0.25 }, 0.65)
    } else if activation < 0.25 && expand < 0.16 && army >= 0.30 && combat_tech >= 0.75 {
        (0.15 + 1.40 * expand - 0.18 * army_price).clamp(if zerg { 0.62 } else { 0.12 }, 0.65)
    } else {
        (0.92 + 1.60 * expand - 0.35 * army_price).clamp(1.0, 1.50)
    };
    EXPANSION_RESERVE_SECONDS * scale
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn future_income_only_releases_the_reserve() {
        // Current cash, then income by the deadline, obligation and price.
        assert!(!can_spend_ahead(49, u32::MAX, 400, 50));
        assert!(!can_spend_ahead(50, 399, 400, 50));
        assert!(can_spend_ahead(50, 400, 400, 50));
        assert!(can_spend_ahead(450, 0, 400, 50));
        assert!(can_spend_ahead(u32::MAX, 1, u32::MAX, 1));
        assert!(!can_spend_ahead(0, 0, 1, 0));
    }

    fn check(zerg: bool, activation: f64, flow: [f64; 6], price: f64, expected: f64) {
        let actual = expansion_seconds(zerg, activation, &flow, price);
        assert!(
            (actual - expected).abs() < 1e-12,
            "expected {expected}, got {actual}"
        );
    }

    #[test]
    fn acute_branch_uses_strict_expansion_cutoffs_and_race_floors() {
        let acute = [0.15, 0.05, 0.25, 0.12, 0.30, 0.13];
        check(false, 0.24, acute, 0.0, 5.1);
        check(false, 0.24, acute, 1.0, 3.0);
        check(true, 0.24, acute, 0.0, 7.44);
        check(false, 0.25, acute, 1.0, 12.0);
        check(
            false,
            0.24,
            [0.14, 0.06, 0.25, 0.12, 0.30, 0.13],
            0.0,
            12.192,
        );
        check(false, 0.24, [0.15, 0.05, 0.25, 0.13, 0.25, 0.17], 0.0, 12.0);
    }

    #[test]
    fn paced_branch_checks_army_and_combined_share() {
        let paced = [0.10, 0.10, 0.30, 0.05, 0.25, 0.20];
        check(false, 0.24, paced, 0.0, 3.48);
        check(false, 0.24, paced, 1.0, 1.44);
        check(true, 0.24, paced, 1.0, 7.44);
        check(
            false,
            0.24,
            [0.04, 0.16, 0.30, 0.05, 0.25, 0.20],
            0.0,
            14.112,
        );
        check(
            false,
            0.24,
            [0.10, 0.10, 0.29, 0.05, 0.26, 0.20],
            0.0,
            12.96,
        );
        check(
            false,
            0.24,
            [0.11, 0.10, 0.30, 0.05, 0.25, 0.19],
            0.0,
            12.96,
        );
    }

    #[test]
    fn normal_window_caps_and_negative_prices_do_not_make_army_cheaper() {
        check(false, 0.50, [0.1, 0.2, 0.2, 0.1, 0.2, 0.2], 0.2, 14.04);
        check(false, 0.50, [0.1, 0.2, 0.2, 0.1, 0.2, 0.2], -0.2, 14.88);
        check(true, 0.50, [0.1, 0.8, 0.1, 0., 0., 0.], 0.0, 18.0);
    }
}
