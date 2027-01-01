//! What a seat can do and what it does, in the car's own numbers.

/// The car's number for "off".
const OFF: u8 = 2;

/// A front seat: above 0 it heats, below 0 it cools.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Seat {
    pub level: i8,
    /// The highest level of heating.
    pub heat: i8,
    /// The highest level of cooling.
    pub cool: i8,
}

impl Seat {
    /// The seat that the first byte of the car's message is about. Nothing when it has neither, or is not known yet.
    #[must_use]
    pub fn heard(byte: u8) -> Option<Self> {
        let (heat, cool) = match byte & 7 {
            1 => (2, 0),
            2 => (3, 0),
            3 => (0, 2),
            4 => (0, 3),
            5 => (2, 2),
            6 => (3, 3),
            _ => return None,
        };
        let level = match (byte >> 3) & 15 {
            OFF => 0,
            // A seat with two levels calls them low and high
            5 if cool == 2 => -2,
            8 if heat == 2 => 2,
            3 => -1,
            4 => -2,
            5 => -3,
            6 => 1,
            7 => 2,
            8 => 3,
            _ => return None,
        };
        Some(Self { level, heat, cool })
    }

    /// The level one step further, if there is one.
    #[must_use]
    pub fn step(self, from: i8, warmer: bool) -> i8 {
        let to = if warmer { from + 1 } else { from - 1 };
        to.clamp(-self.cool, self.heat)
    }

    /// The car's number for a level of this seat.
    #[must_use]
    pub fn number(self, level: i8) -> u8 {
        let most = if level > 0 { self.heat } else { self.cool };
        let high = level.abs() == 2 && most == 2;
        let steps = if high { 3 } else { level.unsigned_abs() };
        match level {
            0 => OFF,
            1.. => 5 + steps,
            _ => 2 + steps,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn heard(option: u8, state: u8) -> Option<Seat> {
        Seat::heard(option | state << 3)
    }

    #[test]
    fn the_car_says_what_a_seat_has_and_does() {
        let full = |level| {
            Some(Seat {
                level,
                heat: 3,
                cool: 3,
            })
        };
        for (state, level) in [(2, 0), (3, -1), (4, -2), (5, -3), (6, 1), (7, 2), (8, 3)] {
            assert_eq!(heard(6, state), full(level), "{state}");
        }
        let steps = |option| heard(option, 2).map(|seat| (seat.heat, seat.cool));
        assert_eq!(
            [1, 2, 3, 4, 5].map(steps),
            [(2, 0), (3, 0), (0, 2), (0, 3), (2, 2)].map(Some)
        );
    }

    #[test]
    fn a_seat_without_either_or_with_a_strange_state_is_not_shown() {
        assert_eq!(heard(0, 2), None);
        assert_eq!(heard(7, 2), None);
        assert_eq!(heard(6, 0), None);
        assert_eq!(heard(6, 15), None);
    }

    #[test]
    fn the_second_of_two_levels_is_the_cars_high() {
        assert_eq!(heard(5, 8).map(|seat| seat.level), Some(2));
        assert_eq!(heard(5, 5).map(|seat| seat.level), Some(-2));
    }

    #[test]
    fn every_level_is_said_as_it_is_heard() {
        for option in 1..=6 {
            let seat = heard(option, 2).expect("a seat");
            for level in -seat.cool..=seat.heat {
                let again = heard(option, seat.number(level)).expect("a seat");
                assert_eq!(again.level, level, "{option}");
            }
        }
    }

    #[test]
    fn steps_go_through_off_and_stop_at_the_ends() {
        let seat = heard(6, 2).expect("a seat");
        assert_eq!(
            [-1, 0, 2, 3].map(|from| seat.step(from, true)),
            [0, 1, 3, 3]
        );
        assert_eq!(
            [1, 0, -2, -3].map(|from| seat.step(from, false)),
            [0, -1, -3, -3]
        );
        assert_eq!(heard(2, 2).expect("a seat").step(0, false), 0);
    }
}
