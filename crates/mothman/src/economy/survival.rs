//! Early standing-army floor from the macro governor's current threat inputs.

#[derive(Clone, Copy, Debug)]
pub struct EarlySurvivalInput {
    pub seconds: f64,
    pub believed_enemy_value: f64,
    pub believed_enemy_supply: f64,
    pub imminent_enemy_supply: f64,
    pub home_threat_value_34: f64,
    pub estimated_enemy_bases: f64,
    pub enemy_production_count: f64,
    pub confirmed_rush: bool,
    pub enemy_stopped_expanding: bool,
    pub under_attack: bool,
    pub active_perimeter_threat: bool,
    pub capital_air_turtle: bool,
    pub cheese_commit: bool,
    /// Only a confirmed Zerg race suppresses production-count inference.
    pub enemy_is_zerg: bool,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct EarlySurvivalFloor {
    pub value: f64,
    pub supply: f64,
}

impl EarlySurvivalInput {
    /// Port of `compute-early-survival-army-floor` in the Racket worker and
    /// expansion governor. An active floor can have zero value.
    pub fn army_floor(self) -> Option<EarlySurvivalFloor> {
        const VALUE_PER_SUPPLY: f64 = 75.0;
        const INNER_HOME_THREAT_VALUE: f64 = 175.0;

        if !(150.0..=390.0).contains(&self.seconds) || self.capital_air_turtle || self.cheese_commit
        {
            return None;
        }
        let enemy_macroing_peacefully = self.estimated_enemy_bases >= 3.0
            && !self.confirmed_rush
            && !self.under_attack
            && !self.active_perimeter_threat
            && self.home_threat_value_34 < INNER_HOME_THREAT_VALUE;
        if enemy_macroing_peacefully {
            return None;
        }
        let production_implied_value = if self.estimated_enemy_bases <= 2.0 && !self.enemy_is_zerg {
            225.0 * (self.enemy_production_count - 1.0).max(0.0)
        } else {
            0.0
        };
        let threat_value = self
            .believed_enemy_value
            .max(0.0)
            .max(VALUE_PER_SUPPLY * self.believed_enemy_supply.max(0.0))
            .max(VALUE_PER_SUPPLY * self.imminent_enemy_supply.max(0.0))
            .max(self.home_threat_value_34.max(0.0))
            .max(production_implied_value);
        let aggression_present = self.confirmed_rush
            || self.enemy_stopped_expanding
            || self.under_attack
            || self.active_perimeter_threat
            || (self.estimated_enemy_bases <= 1.0
                && (threat_value >= 600.0
                    || (!self.enemy_is_zerg && self.enemy_production_count >= 2.0)))
            || (self.estimated_enemy_bases <= 2.0
                && (threat_value >= 1550.0
                    || (!self.enemy_is_zerg
                        && self.enemy_production_count >= 3.0
                        && threat_value >= 800.0)));
        if !aggression_present {
            return None;
        }
        let value = 0.70 * threat_value;
        Some(EarlySurvivalFloor {
            value,
            supply: value / VALUE_PER_SUPPLY,
        })
    }
}

/// The visible component of s-safe-base with arrival probability one at
/// home. Fog estimates and inferred production pressure are unavailable
/// in the local opening. The survival floor can only raise this minimum.
pub fn home_safe_supply(home_supply: f64, survival: Option<EarlySurvivalFloor>) -> f64 {
    let visible = 0.90 * home_supply.max(0.);
    visible.max(survival.map_or(0., |f| f.supply))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn use_the_stricter_supply_requirement_at_home() {
        let floor = Some(EarlySurvivalFloor {
            supply: 3.,
            value: 225.,
        });
        assert_eq!(home_safe_supply(0., None), 0.);
        assert_eq!(home_safe_supply(2., floor), 3.);
        assert_eq!(home_safe_supply(5., floor), 4.5);
    }

    #[test]
    fn matches_racket_early_survival_governor_samples() {
        // Samples from calls to the public Racket compute-early-survival-army-floor.
        // Integers recorded as floats here preserve the real-valued input contract.
        let cases = [
            (
                [149.99, 600.0, 0.0, 0.0, 0.0, 1.0, 1.0],
                [false, false, false, false, false, false, true],
                None,
            ),
            (
                [150.0, 600.0, 0.0, 0.0, 0.0, 1.0, 1.0],
                [false, false, false, false, false, false, true],
                Some((420.0, 5.6)),
            ),
            (
                [390.0, 0.0, 9.0, 12.0, 0.0, 1.0, 1.0],
                [false, false, false, false, false, false, true],
                Some((630.0, 8.4)),
            ),
            (
                [390.01, 600.0, 0.0, 0.0, 0.0, 1.0, 1.0],
                [false, false, false, false, false, false, true],
                None,
            ),
            (
                [220.0, 0.0, 0.0, 0.0, 0.0, 1.0, 2.0],
                [false, false, false, false, false, false, false],
                Some((157.5, 2.1)),
            ),
            (
                [220.0, 0.0, 0.0, 0.0, 0.0, 1.0, 2.0],
                [false, false, false, false, false, false, true],
                None,
            ),
            (
                [220.0, 799.99, 0.0, 0.0, 0.0, 2.0, 3.0],
                [false, false, false, false, false, false, false],
                None,
            ),
            (
                [220.0, 800.0, 0.0, 0.0, 0.0, 2.0, 3.0],
                [false, false, false, false, false, false, false],
                Some((560.0, 7.466666666666667)),
            ),
            (
                [220.0, 1549.99, 0.0, 0.0, 0.0, 2.0, 4.0],
                [false, false, false, false, false, false, true],
                None,
            ),
            (
                [220.0, 1550.0, 0.0, 0.0, 0.0, 2.0, 4.0],
                [false, false, false, false, false, false, true],
                Some((1085.0, 14.466666666666667)),
            ),
            (
                [220.0, 0.0, 0.0, 0.0, 0.0, 2.0, 5.0],
                [false, false, false, false, false, false, false],
                Some((630.0, 8.4)),
            ),
            (
                [220.0, 0.0, 0.0, 0.0, 174.99, 3.0, 8.0],
                [false, true, false, false, false, false, false],
                None,
            ),
            (
                [220.0, 0.0, 0.0, 0.0, 175.0, 3.0, 8.0],
                [false, true, false, false, false, false, false],
                Some((122.49999999999999, 1.633333333333333)),
            ),
            (
                [220.0, 0.0, 0.0, 0.0, 175.0, 3.0, 8.0],
                [false, false, false, false, false, false, false],
                None,
            ),
            (
                [220.0, 500.0, 0.0, 0.0, 1.0, 4.0, 1.0],
                [true, false, false, false, false, false, true],
                Some((350.0, 4.666666666666667)),
            ),
            (
                [220.0, 0.0, 0.0, 0.0, 500.0, 4.0, 1.0],
                [false, false, true, false, false, false, true],
                Some((350.0, 4.666666666666667)),
            ),
            (
                [220.0, 0.0, 0.0, 5.0, 500.0, 4.0, 1.0],
                [false, false, false, true, false, false, true],
                Some((350.0, 4.666666666666667)),
            ),
            (
                [220.0, -1.0, -2.0, -3.0, -4.0, 2.0, 1.0],
                [true, false, false, false, false, false, true],
                Some((0.0, 0.0)),
            ),
            (
                [220.0, 600.0, 0.0, 0.0, 0.0, 1.0, 1.0],
                [true, false, false, false, true, false, true],
                None,
            ),
            (
                [220.0, 600.0, 0.0, 0.0, 0.0, 1.0, 1.0],
                [true, false, false, false, false, true, true],
                None,
            ),
        ];
        for (index, (values, flags, expected)) in cases.into_iter().enumerate() {
            let [
                seconds,
                believed_enemy_value,
                believed_enemy_supply,
                imminent_enemy_supply,
                home_threat_value_34,
                estimated_enemy_bases,
                enemy_production_count,
            ] = values;
            let [
                confirmed_rush,
                enemy_stopped_expanding,
                under_attack,
                active_perimeter_threat,
                capital_air_turtle,
                cheese_commit,
                enemy_is_zerg,
            ] = flags;
            let input = EarlySurvivalInput {
                seconds,
                believed_enemy_value,
                believed_enemy_supply,
                imminent_enemy_supply,
                home_threat_value_34,
                estimated_enemy_bases,
                enemy_production_count,
                confirmed_rush,
                enemy_stopped_expanding,
                under_attack,
                active_perimeter_threat,
                capital_air_turtle,
                cheese_commit,
                enemy_is_zerg,
            };
            let result = input.army_floor().map(|floor| (floor.value, floor.supply));
            assert_eq!(result, expected, "Racket sample {index}");
        }
    }
}
