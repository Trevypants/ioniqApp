//! The rules: what the car said, what the driver wants, and what is sent.

use std::fmt::Write;
use std::time::Duration;

use crate::seat::Seat;

/// Taps within this time count together.
const TOGETHER: Duration = Duration::from_millis(300);
/// So long the wanted state is shown. Then the real one again.
const PATIENCE: Duration = Duration::from_secs(3);
/// So long after a second command, the car may still tell what the first one did.
const SETTLED: Duration = Duration::from_secs(1);

/// The car's numbers for its messages.
pub const CLIMATE: u32 = 0x380;
pub const DRIVER: u32 = 0x496;
pub const PASSENGER: u32 = 0x475;
pub const WHEEL: u32 = 0x418;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tap {
    Seat { passenger: bool, warmer: bool },
    Wheel,
}

impl Tap {
    #[must_use]
    pub fn parse(name: &str) -> Option<Self> {
        let seat = |passenger, warmer| Some(Self::Seat { passenger, warmer });
        match name {
            "driver-warmer" => seat(false, true),
            "driver-cooler" => seat(false, false),
            "passenger-warmer" => seat(true, true),
            "passenger-cooler" => seat(true, false),
            "wheel" => Some(Self::Wheel),
            _ => None,
        }
    }
}

/// A button of the car's climate screen: pressed, held, and let go.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Press {
    pub held: u16,
    pub down: [u8; 11],
    pub up: [u8; 11],
}

fn message(id: u16, byte: usize, value: u8) -> [u8; 11] {
    let mut message = [0xFF; 11];
    [message[0], message[1]] = id.to_be_bytes();
    message[2] = 8;
    message[3 + byte] = value;
    message
}

#[derive(Clone, Copy, Debug)]
struct Goal<T> {
    want: T,
    tapped: Duration,
    sent: Option<Duration>,
    /// The car may still be busy with an earlier command, so what it says now is not the last word.
    busy: bool,
}

impl<T: PartialEq + Copy> Goal<T> {
    fn new(want: T, tapped: Duration) -> Self {
        Self {
            want,
            tapped,
            sent: None,
            busy: false,
        }
    }

    /// Whether it is still wanted: not once the car has done it, and not for ever.
    fn open(&self, real: T, now: Duration) -> bool {
        self.sent.is_none_or(|sent| {
            let late = self.busy && now < sent + SETTLED;
            (late || self.want != real) && now < sent + PATIENCE
        })
    }

    /// True once, when it is time to send it.
    fn due(&mut self, wait: Duration, now: Duration) -> bool {
        let due = self.sent.is_none() && now >= self.tapped + wait;
        if due {
            self.sent = Some(now);
        }
        due
    }
}

#[derive(Debug, Default)]
pub struct Comfort {
    /// The numbers of the messages mean this only in cars that also send the climate's.
    known_car: bool,
    seats: [Option<Seat>; 2],
    wheel: Option<bool>,
    seat_goals: [Option<Goal<i8>>; 2],
    wheel_goal: Option<Goal<bool>>,
}

impl Comfort {
    /// The car said something.
    pub fn hear(&mut self, id: u32, data: [u8; 8]) {
        match id {
            CLIMATE => self.known_car = true,
            DRIVER => self.seats[0] = Seat::heard(data[0]),
            PASSENGER => self.seats[1] = Seat::heard(data[0]),
            WHEEL => self.wheel = Some(data[1] & 4 != 0),
            _ => {}
        }
    }

    /// Whether the car has said everything that the row shows.
    #[must_use]
    pub fn complete(&self) -> bool {
        self.known_car && self.seats.iter().all(Option::is_some) && self.wheel.is_some()
    }

    pub fn tap(&mut self, tap: Tap, now: Duration) {
        if !self.known_car {
            return;
        }
        match tap {
            Tap::Seat { passenger, warmer } => {
                let place = usize::from(passenger);
                let goal = &mut self.seat_goals[place];
                *goal = self.seats[place].map(|seat| {
                    let from = goal.map_or(seat.level, |goal| goal.want);
                    Goal {
                        busy: goal.is_some_and(|goal| goal.busy || goal.sent.is_some()),
                        ..Goal::new(seat.step(from, warmer), now)
                    }
                });
            }
            // The command switches over, so a second one would undo the first
            Tap::Wheel => {
                self.wheel_goal = self
                    .wheel_goal
                    .or_else(|| self.wheel.map(|on| Goal::new(!on, now)));
            }
        }
    }

    /// What has to be sent now.
    pub fn due(&mut self, now: Duration) -> Vec<Press> {
        let mut presses = Vec::new();
        for (place, (seat, goal)) in self.seats.iter().zip(&mut self.seat_goals).enumerate() {
            *goal = seat.and_then(|seat| {
                let mut goal = (*goal)?;
                if goal.due(TOGETHER, now) && (goal.busy || goal.want != seat.level) {
                    let number = seat.number(goal.want);
                    let value = if place == 0 {
                        number << 4 | 0x0F
                    } else {
                        0xF0 | number
                    };
                    presses.push(Press {
                        held: 120,
                        down: message(0x4A2, 4, value),
                        up: message(0x4A2, 4, 0xFF),
                    });
                }
                goal.open(seat.level, now).then_some(goal)
            });
        }
        self.wheel_goal = self.wheel_goal.zip(self.wheel).and_then(|(mut goal, on)| {
            if goal.due(Duration::ZERO, now) {
                presses.push(Press {
                    held: 300,
                    down: message(0x4CA, 6, 0x7F),
                    up: message(0x4CA, 6, 0x3F),
                });
            }
            goal.open(on, now).then_some(goal)
        });
        presses
    }

    /// What the card shows, as words. What the car has not said is left out.
    #[must_use]
    pub fn line(&self) -> String {
        let mut line = String::new();
        if !self.known_car {
            return line;
        }
        for (name, (seat, goal)) in ["driver", "passenger"]
            .iter()
            .zip(self.seats.iter().zip(&self.seat_goals))
        {
            if let Some(seat) = seat {
                let level = goal.map_or(seat.level, |goal| goal.want);
                let (heat, cool) = (seat.heat, seat.cool);
                write!(line, " {name}={level}/{heat}/{cool}").unwrap_or_default();
            }
        }
        if let Some(on) = self.wheel {
            let on = self.wheel_goal.map_or(on, |goal| goal.want);
            write!(line, " wheel={}", u8::from(on)).unwrap_or_default();
        }
        line
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const WARMER: Tap = Tap::Seat {
        passenger: false,
        warmer: true,
    };
    const COOLER: Tap = Tap::Seat {
        passenger: false,
        warmer: false,
    };

    fn at(ms: u64) -> Duration {
        Duration::from_millis(ms)
    }

    /// A seat with everything, in this state.
    fn seat(state: u8) -> [u8; 8] {
        [6 | state << 3, 0, 0, 0, 0, 0, 0, 0]
    }

    fn wheel(on: bool) -> [u8; 8] {
        [0, if on { 4 } else { 0 }, 0, 0, 0, 0, 0, 0]
    }

    /// Everything is off, and the car has said so.
    fn comfort() -> Comfort {
        let mut comfort = Comfort::default();
        comfort.hear(CLIMATE, [0; 8]);
        comfort.hear(DRIVER, seat(2));
        comfort.hear(PASSENGER, seat(2));
        comfort.hear(WHEEL, wheel(false));
        comfort
    }

    fn hex(presses: &[Press]) -> Vec<String> {
        let hex = |bytes: [u8; 11]| bytes.map(|byte| format!("{byte:02X}")).concat();
        presses
            .iter()
            .map(|press| format!("{} {} {}", press.held, hex(press.down), hex(press.up)))
            .collect()
    }

    #[test]
    fn shows_what_the_car_says() {
        let mut comfort = comfort();
        assert_eq!(comfort.line(), " driver=0/3/3 passenger=0/3/3 wheel=0");
        comfort.hear(DRIVER, seat(7));
        comfort.hear(PASSENGER, seat(3));
        comfort.hear(WHEEL, wheel(true));
        comfort.hear(0x123, [255; 8]);
        assert_eq!(comfort.line(), " driver=2/3/3 passenger=-1/3/3 wheel=1");
    }

    #[test]
    fn leaves_out_what_the_car_has_not_said() {
        let mut comfort = Comfort::default();
        comfort.hear(DRIVER, seat(2));
        assert_eq!(comfort.line(), "");
        assert!(!comfort.complete());
        comfort.hear(CLIMATE, [0; 8]);
        assert_eq!(comfort.line(), " driver=0/3/3");
        assert!(!comfort.complete());
        comfort.hear(PASSENGER, seat(2));
        assert!(!comfort.complete());
        comfort.hear(WHEEL, wheel(false));
        assert!(comfort.complete());
    }

    #[test]
    fn a_seat_is_set_with_the_command_of_the_cars_own_screen() {
        let mut comfort = comfort();
        comfort.tap(WARMER, at(0));
        comfort.tap(
            Tap::Seat {
                passenger: true,
                warmer: false,
            },
            at(0),
        );
        assert_eq!(comfort.due(at(299)), []);
        assert_eq!(
            hex(&comfort.due(at(300))),
            [
                "120 04A208FFFFFFFF6FFFFFFF 04A208FFFFFFFFFFFFFFFF",
                "120 04A208FFFFFFFFF3FFFFFF 04A208FFFFFFFFFFFFFFFF"
            ]
        );
        assert_eq!(comfort.due(at(400)), []);
    }

    #[test]
    fn quick_taps_are_one_command() {
        let mut comfort = comfort();
        for tap in 0..5 {
            comfort.tap(WARMER, at(tap * 200));
            assert_eq!(comfort.due(at(tap * 200)), []);
        }
        assert_eq!(comfort.line(), " driver=3/3/3 passenger=0/3/3 wheel=0");
        assert_eq!(
            hex(&comfort.due(at(1100))),
            ["120 04A208FFFFFFFF8FFFFFFF 04A208FFFFFFFFFFFFFFFF"]
        );
    }

    #[test]
    fn there_and_back_sends_nothing() {
        let mut comfort = comfort();
        comfort.tap(WARMER, at(0));
        comfort.tap(COOLER, at(100));
        assert_eq!(comfort.due(at(400)), []);
        assert_eq!(comfort.line(), " driver=0/3/3 passenger=0/3/3 wheel=0");
    }

    #[test]
    fn a_tap_back_counts_also_before_the_car_has_answered() {
        let mut comfort = comfort();
        comfort.tap(WARMER, at(0));
        assert_eq!(comfort.due(at(300)).len(), 1);
        comfort.tap(WARMER, at(400));
        comfort.tap(COOLER, at(450));
        comfort.tap(COOLER, at(500));
        assert_eq!(
            hex(&comfort.due(at(800))),
            ["120 04A208FFFFFFFF2FFFFFFF 04A208FFFFFFFFFFFFFFFF"]
        );
    }

    #[test]
    fn a_late_answer_to_the_first_tap_does_not_undo_the_last_one() {
        let mut comfort = comfort();
        comfort.tap(WARMER, at(0));
        assert_eq!(comfort.due(at(300)).len(), 1);
        comfort.tap(COOLER, at(400));
        assert_eq!(comfort.due(at(700)).len(), 1);
        // The answer to the first
        comfort.hear(DRIVER, seat(6));
        assert_eq!(comfort.due(at(740)), []);
        assert!(comfort.line().contains("driver=0/"));
        comfort.tap(WARMER, at(750));
        assert_eq!(
            hex(&comfort.due(at(1050))),
            ["120 04A208FFFFFFFF6FFFFFFF 04A208FFFFFFFFFFFFFFFF"]
        );
        // From then on the car has the last word again
        comfort.hear(DRIVER, seat(2));
        assert_eq!(comfort.due(at(4050)), []);
        assert!(comfort.line().contains("driver=0/"));
    }

    #[test]
    fn what_was_wanted_is_shown_until_the_car_follows_or_does_not() {
        let mut followed = comfort();
        followed.tap(WARMER, at(0));
        assert_eq!(followed.due(at(300)).len(), 1);
        followed.hear(DRIVER, seat(6));
        assert_eq!(followed.due(at(500)), []);
        // Somebody presses the button on the console
        followed.hear(DRIVER, seat(8));
        assert_eq!(followed.line(), " driver=3/3/3 passenger=0/3/3 wheel=0");

        let mut ignored = comfort();
        ignored.tap(WARMER, at(0));
        assert_eq!(ignored.due(at(300)).len(), 1);
        assert_eq!(ignored.due(at(3299)), []);
        assert_eq!(ignored.line(), " driver=1/3/3 passenger=0/3/3 wheel=0");
        assert_eq!(ignored.due(at(3300)), []);
        assert_eq!(ignored.line(), " driver=0/3/3 passenger=0/3/3 wheel=0");
    }

    #[test]
    fn the_wheel_switches_over_once() {
        let mut comfort = comfort();
        comfort.tap(Tap::Wheel, at(0));
        comfort.tap(Tap::Wheel, at(10));
        assert_eq!(
            hex(&comfort.due(at(10))),
            ["300 04CA08FFFFFFFFFFFF7FFF 04CA08FFFFFFFFFFFF3FFF"]
        );
        comfort.tap(Tap::Wheel, at(500));
        assert_eq!(comfort.due(at(600)), []);
        assert_eq!(comfort.line(), " driver=0/3/3 passenger=0/3/3 wheel=1");
        comfort.hear(WHEEL, wheel(true));
        assert_eq!(comfort.due(at(700)), []);
        comfort.tap(Tap::Wheel, at(800));
        assert_eq!(comfort.due(at(800)).len(), 1);
        assert_eq!(comfort.line(), " driver=0/3/3 passenger=0/3/3 wheel=0");
    }

    #[test]
    fn nothing_is_sent_to_what_the_car_has_not_said() {
        let every = [
            "driver-warmer",
            "driver-cooler",
            "passenger-warmer",
            "passenger-cooler",
            "wheel",
        ];
        let mut silent = Comfort::default();
        silent.hear(DRIVER, seat(2));
        let mut partly = Comfort::default();
        partly.hear(CLIMATE, [0; 8]);
        for name in every {
            let tap = Tap::parse(name).expect("a tap");
            silent.tap(tap, at(0));
            partly.tap(tap, at(0));
        }
        assert_eq!(silent.due(at(1000)), []);
        assert_eq!(partly.due(at(1000)), []);
        assert_eq!(Tap::parse("window"), None);
    }
}
