//! When to look for a new version, and looking.

use std::sync::mpsc::{RecvTimeoutError, channel};
use std::thread;
use std::time::Duration;

use crate::car::{Car, Radio};
use crate::github::{fetch, list};
use crate::store::{Place, State, Store};
use crate::version::Version;
use crate::web::{Stop, Trouble, Web};

/// Once a day, also when the day's drive starts a little earlier.
const PAUSE_SECONDS: u64 = 20 * 3600;
/// After a look that found no network, for example. The phone waits for the hotspot after each.
const RETRY_SECONDS: u64 = 3 * 3600;
/// How many times to try to bring the hotspot back.
const TRIES: u8 = 6;

/// Has it been long enough? `now` is in seconds since 1970.
#[must_use]
pub fn is_time(now: u64, state: &State) -> bool {
    // A clock that was set back must not stop it for long
    let waited = |since: Option<u64>, pause: u64| {
        since
            .and_then(|since| now.checked_sub(since))
            .is_none_or(|ago| ago >= pause)
    };
    state.auto && waited(state.looked, PAUSE_SECONDS) && waited(state.attempted, RETRY_SECONDS)
}

/// Finds the moment after a drive.
#[derive(Debug, Default)]
pub struct Drive {
    driven: bool,
}

impl Drive {
    /// True once, when the car was switched on and off again and no phone is connected any more.
    pub fn ended(&mut self, ignition: Option<bool>, phone: impl FnOnce() -> bool) -> bool {
        self.driven |= ignition == Some(true);
        let ended = self.driven && ignition == Some(false) && !phone();
        self.driven &= !ended;
        ended
    }
}

/// Looks for a version that is newer than the one in the car, and fetches it. The radio is used as it is if it is on a
/// network. Otherwise it connects to a saved one, and is given back afterwards, whatever happens.
///
/// # Errors
///
/// When it could not find out, or not fetch it.
pub fn look(
    car: &dyn Car,
    web: &dyn Web,
    store: &Store,
    stop: &Stop,
    now: u64,
) -> Result<Option<Version>, Trouble> {
    let check = || check(car, web, store, stop, now);
    let radio = car.radio();
    match radio {
        Radio::Network => return check(),
        Radio::Unknown => return Err(Trouble::NoNetwork),
        Radio::Hotspot | Radio::Off => {}
    }
    let saved = car.saved_networks();
    if saved.is_empty() {
        return Err(Trouble::NoneSaved);
    }
    // Written down first: the program may be ended before the hotspot is back
    if radio == Radio::Hotspot {
        car.set_owed(TRIES);
    }
    let joined = saved
        .iter()
        .any(|network| !stop.is_set() && car.join(network));
    let result = match (stop.is_set(), joined) {
        (true, _) => Err(Trouble::Stopped),
        (false, true) => check(),
        (false, false) => Err(Trouble::NoneInRange),
    };
    // Either of them leaves the network
    if radio == Radio::Hotspot {
        repay_hotspot(car);
    } else {
        car.leave();
    }
    result
}

/// Brings the hotspot back if that is still to be done. It can fail, so this is called until it worked, or was tried
/// often enough.
pub fn repay_hotspot(car: &dyn Car) {
    let owed = car.owed();
    let Some(left) = owed.checked_sub(1) else {
        return;
    };
    match car.radio() {
        // The local server does not answer. That is no try
        Radio::Unknown => return,
        // It is back, and starting it again would end it for a while
        Radio::Hotspot => return car.set_owed(0),
        // Before the first try this is our network. Later it is one that the driver chose
        Radio::Network if owed < TRIES => return car.set_owed(0),
        Radio::Network | Radio::Off => {}
    }
    car.set_owed(left);
    car.hotspot_back();
    if car.radio() == Radio::Hotspot {
        car.set_owed(0);
    }
}

fn check(
    car: &dyn Car,
    web: &dyn Web,
    store: &Store,
    stop: &Stop,
    now: u64,
) -> Result<Option<Version>, Trouble> {
    let listed = list(web, stop)?;
    let installed = car.installed().version;
    let missing = |place, version| store.kept(place).is_none_or(|kept| kept.version != version);
    let unfinished = store.state().unfinished;
    let newer = listed
        .first()
        .filter(|one| Some(one.version) > installed || Some(one.version.to_string()) == unfinished);
    newer
        .filter(|one| missing(Place::Ready, one.version))
        .map_or(Ok(()), |one| fetch(web, one, store, Place::Ready, stop))?;
    // The way back. The new version is worth having without it, so a trouble here does not count.
    // After an installation that did not end well, the one that is kept is still the last good one
    listed
        .iter()
        .filter(|one| Some(one.version) == installed && missing(Place::Current, one.version))
        .filter(|one| Some(one.version.to_string()) != unfinished)
        .for_each(|one| fetch(web, one, store, Place::Current, stop).unwrap_or_default());
    let tried = listed.first().is_some_and(|one| one.accepted);
    store.change(&|state| {
        state.looked = Some(now);
        state.tried = tried;
    })?;
    Ok(newer.map(|one| one.version))
}

/// Does the work, and stops it when the car is switched on.
pub fn unless_started(car: &dyn Car, stop: &Stop, work: &mut dyn FnMut()) {
    let (done, wait) = channel::<()>();
    thread::scope(|scope| {
        scope.spawn(move || {
            while wait.recv_timeout(Duration::from_millis(500)) == Err(RecvTimeoutError::Timeout) {
                if car.ignition() == Some(true) {
                    stop.set();
                }
            }
        });
        work();
        drop(done);
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::{FakeCar, FakeGithub, Signer, release, wait_until};
    use std::sync::Mutex;
    use tempfile::TempDir;

    const NOW: u64 = 1_800_000_000;
    const HOUR: u64 = 3600;

    fn looked(ago: u64) -> State {
        State {
            looked: Some(NOW - ago),
            ..State::default()
        }
    }

    #[test]
    fn it_is_time_once_a_day() {
        assert!(is_time(NOW, &State::default()));
        assert!(is_time(NOW, &looked(20 * HOUR)));
        assert!(!is_time(NOW, &looked(19 * HOUR)));
        assert!(!is_time(
            NOW,
            &State {
                auto: false,
                ..State::default()
            }
        ));
    }

    #[test]
    fn a_clock_that_was_set_back_does_not_stop_it() {
        assert!(is_time(
            NOW,
            &State {
                looked: Some(NOW + 1000 * HOUR),
                ..State::default()
            }
        ));
    }

    #[test]
    fn it_looks_after_a_drive_and_only_once() {
        let mut drive = Drive::default();
        for (ignition, phone, looks, why) in [
            (Some(false), false, false, "a door woke the screen"),
            (Some(true), false, false, "driving"),
            (None, false, false, "no answer"),
            (Some(false), true, false, "a phone is still connected"),
            (Some(false), false, true, "parked and left"),
            (Some(false), false, false, "it looked already"),
            (Some(true), false, false, "driving again"),
            (Some(false), false, true, "the next drive ended"),
        ] {
            assert_eq!(drive.ended(ignition, || phone), looks, "{why}");
        }
    }

    struct Setup {
        folder: TempDir,
        signer: Signer,
        github: FakeGithub,
        car: FakeCar,
        stop: Stop,
    }

    impl Setup {
        fn new(installed: &str, published: &[&str]) -> Self {
            let signer = Signer::new();
            let mut github = FakeGithub::default();
            for name in published {
                github.publish(&release(name, &signer));
            }
            Self {
                folder: tempfile::tempdir().expect("a folder"),
                signer,
                github,
                car: FakeCar::with(installed),
                stop: Stop::default(),
            }
        }

        fn store(&self) -> Store {
            Store::open(self.folder.path().join("updates"), self.signer.public()).expect("a store")
        }

        fn look(&self) -> Result<Option<String>, Trouble> {
            look(&self.car, &self.github, &self.store(), &self.stop, NOW)
                .map(|found| found.map(|version| version.to_string()))
        }

        fn kept(&self, place: Place) -> Option<String> {
            self.store()
                .kept(place)
                .map(|manifest| manifest.version.to_string())
        }
    }

    #[test]
    fn a_new_version_is_fetched_with_the_way_back() {
        let setup = Setup::new("aio-v1.2.0", &["aio-v1.1.0", "aio-v1.2.0", "aio-v1.3.0"]);
        assert_eq!(setup.look(), Ok(Some("aio-v1.3.0".into())));
        assert_eq!(setup.kept(Place::Ready).as_deref(), Some("aio-v1.3.0"));
        assert_eq!(setup.kept(Place::Current).as_deref(), Some("aio-v1.2.0"));
        assert_eq!(setup.store().state().looked, Some(NOW));
        assert!(setup.store().state().tried);
        assert_eq!(setup.car.did(), ["join Work", "join Home", "hotspot"]);
    }

    #[test]
    fn remembers_that_a_version_was_not_tried_yet() {
        let mut setup = Setup::new("aio-v1.2.0", &["aio-v1.3.0"]);
        setup.github.change(|one| one["prerelease"] = true.into());
        assert!(setup.look().is_ok());
        assert!(!setup.store().state().tried);
    }

    #[test]
    fn what_is_there_already_is_not_fetched_again() {
        let mut setup = Setup::new("aio-v1.2.0", &["aio-v1.2.0", "aio-v1.3.0"]);
        assert!(setup.look().is_ok());
        // Only the list may be asked for now
        setup.github.fail_at(8, Trouble::Odd);
        assert_eq!(setup.look(), Ok(Some("aio-v1.3.0".into())));
    }

    #[test]
    fn without_anything_newer_nothing_is_offered() {
        for published in [&["aio-v1.1.0"][..], &["aio-v1.2.0"], &[]] {
            let setup = Setup::new("aio-v1.2.0", published);
            assert_eq!(setup.look(), Ok(None), "{published:?}");
            assert_eq!(setup.kept(Place::Ready), None);
            assert_eq!(setup.store().state().looked, Some(NOW));
        }
    }

    #[test]
    fn a_car_that_does_not_know_its_version_gets_the_newest() {
        let setup = Setup::new("aio-test", &["aio-v1.1.0"]);
        assert_eq!(setup.look(), Ok(Some("aio-v1.1.0".into())));
        assert_eq!(setup.kept(Place::Current), None);
    }

    #[test]
    fn without_the_way_back_the_new_version_is_still_offered() {
        let mut setup = Setup::new("aio-v1.2.0", &["aio-v1.2.0", "aio-v1.3.0"]);
        setup.github.fail_at(5, Trouble::Odd);
        assert_eq!(setup.look(), Ok(Some("aio-v1.3.0".into())));
        assert_eq!(setup.kept(Place::Current), None);
    }

    #[test]
    fn after_a_look_that_failed_it_waits_a_little() {
        let attempted = |ago: u64| State {
            attempted: Some(NOW - ago),
            ..State::default()
        };
        assert!(is_time(NOW, &attempted(3 * HOUR)));
        assert!(!is_time(NOW, &attempted(2 * HOUR)));
    }

    #[test]
    fn a_hotspot_that_does_not_come_back_is_tried_again() {
        let mut setup = Setup::new("aio-v1.2.0", &[]);
        setup.car.hotspot_fails = Mutex::new(2);
        assert!(setup.look().is_ok());
        assert_eq!(setup.car.owed(), 5);
        repay_hotspot(&setup.car);
        assert_eq!(setup.car.owed(), 4);
        repay_hotspot(&setup.car);
        assert_eq!(setup.car.owed(), 0);
        let before = setup.car.did();
        repay_hotspot(&setup.car);
        assert_eq!(setup.car.did(), before, "it is there");
    }

    #[test]
    fn a_hotspot_that_never_comes_back_is_given_up() {
        let mut setup = Setup::new("aio-v1.2.0", &[]);
        setup.car.hotspot_fails = Mutex::new(u8::MAX);
        assert!(setup.look().is_ok());
        for _ in 0..10 {
            repay_hotspot(&setup.car);
        }
        let tries = setup
            .car
            .did()
            .iter()
            .filter(|what| *what == "hotspot")
            .count();
        assert_eq!(tries, 6);
    }

    #[test]
    fn a_hotspot_or_network_that_is_there_is_left_alone() {
        for (radio, owed, left) in [
            (Radio::Hotspot, 6, 0),
            (Radio::Network, 5, 0),
            (Radio::Unknown, 5, 5),
        ] {
            let mut setup = Setup::new("aio-v1.2.0", &[]);
            setup.car.radio = radio;
            setup.car.set_owed(owed);
            repay_hotspot(&setup.car);
            assert_eq!(setup.car.owed(), left, "{radio:?}");
            assert_eq!(setup.car.did(), Vec::<String>::new(), "{radio:?}");
        }
    }

    #[test]
    fn our_own_network_gives_way_to_the_hotspot() {
        let mut setup = Setup::new("aio-v1.2.0", &[]);
        setup.car.radio = Radio::Network;
        setup.car.set_owed(6);
        repay_hotspot(&setup.car);
        assert_eq!(setup.car.did(), ["hotspot"]);
    }

    #[test]
    fn a_damaged_package_of_an_unfinished_version_is_fetched_again() {
        let setup = Setup::new("aio-v1.3.0", &["aio-v1.3.0"]);
        setup
            .store()
            .change(&|state| state.unfinished = Some("aio-v1.3.0".into()))
            .expect("saved");
        assert_eq!(setup.look(), Ok(Some("aio-v1.3.0".into())));
        assert!(setup.store().kept(Place::Ready).is_some());
    }

    #[test]
    fn the_hotspot_is_owed_before_it_ends() {
        let setup = Setup::new("aio-v1.2.0", &[]);
        assert!(setup.look().is_ok());
        assert_eq!(*setup.car.owed_while_joining.lock().expect("a number"), 6);
    }

    #[test]
    fn a_part_of_a_version_is_no_way_back() {
        let setup = Setup::new("aio-v1.3.0", &["aio-v1.3.0"]);
        setup
            .store()
            .change(&|state| state.unfinished = Some("aio-v1.3.0".into()))
            .expect("saved");
        assert!(setup.look().is_ok());
        assert!(setup.store().kept(Place::Current).is_none());
        setup
            .store()
            .change(&|state| state.unfinished = None)
            .expect("saved");
        assert!(setup.look().is_ok());
        assert!(setup.store().kept(Place::Current).is_some());
    }

    #[test]
    fn a_release_that_is_not_ours_is_not_offered() {
        let mut setup = Setup::new("aio-v1.2.0", &[]);
        setup.github.publish(&release("aio-v1.3.0", &Signer::new()));
        assert_eq!(setup.look(), Err(Trouble::NotOurs));
        assert_eq!(setup.store().state().looked, None);
    }

    #[test]
    fn on_a_network_already_the_radio_is_left_alone() {
        let mut setup = Setup::new("aio-v1.2.0", &["aio-v1.3.0"]);
        setup.car.radio = Radio::Network;
        assert_eq!(setup.look(), Ok(Some("aio-v1.3.0".into())));
        assert_eq!(setup.car.did(), Vec::<String>::new());
    }

    #[test]
    fn a_hotspot_that_was_off_stays_off() {
        let mut setup = Setup::new("aio-v1.2.0", &["aio-v1.3.0"]);
        setup.car.radio = Radio::Off;
        assert!(setup.look().is_ok());
        assert_eq!(setup.car.did(), ["join Work", "join Home", "leave"]);
    }

    #[test]
    fn nothing_is_touched_when_the_radio_is_unknown_or_no_network_is_saved() {
        let mut setup = Setup::new("aio-v1.2.0", &["aio-v1.3.0"]);
        setup.car.radio = Radio::Unknown;
        assert_eq!(setup.look(), Err(Trouble::NoNetwork));
        setup.car.radio = Radio::Hotspot;
        setup.car.saved = Vec::new();
        assert_eq!(setup.look(), Err(Trouble::NoneSaved));
        assert_eq!(setup.car.did(), Vec::<String>::new());
        assert_eq!(setup.store().state().looked, None);
    }

    #[test]
    fn away_from_home_the_hotspot_comes_back() {
        let mut setup = Setup::new("aio-v1.2.0", &["aio-v1.3.0"]);
        setup.car.in_range = "Nowhere";
        assert_eq!(setup.look(), Err(Trouble::NoneInRange));
        assert_eq!(setup.car.did(), ["join Work", "join Home", "hotspot"]);
    }

    #[test]
    fn the_hotspot_comes_back_after_an_error() {
        let mut setup = Setup::new("aio-v1.2.0", &["aio-v1.3.0"]);
        setup.github.fail_at(0, Trouble::Clock);
        assert_eq!(setup.look(), Err(Trouble::Clock));
        assert_eq!(setup.car.did().last().map(String::as_str), Some("hotspot"));
        assert_eq!(setup.store().state().looked, None);
    }

    #[test]
    fn a_stop_while_connecting_ends_it_and_brings_the_hotspot_back() {
        for in_range in ["Work", "Home"] {
            let mut setup = Setup::new("aio-v1.2.0", &["aio-v1.3.0"]);
            setup.car.in_range = in_range;
            setup.car.stopped_while_joining = Some(setup.stop.clone());
            assert_eq!(setup.look(), Err(Trouble::Stopped));
            assert_eq!(setup.car.did(), ["join Work", "hotspot"]);
        }
    }

    #[test]
    fn storage_that_cannot_remember_is_a_trouble() {
        let setup = Setup::new("aio-v1.2.0", &[]);
        let store = setup.store();
        std::fs::create_dir(setup.folder.path().join("updates/state.json.new"))
            .expect("in the way");
        assert_eq!(
            look(&setup.car, &setup.github, &store, &setup.stop, NOW),
            Err(Trouble::Storage)
        );
    }

    #[test]
    fn starting_the_car_stops_the_work() {
        let car = FakeCar::with("aio-v1.2.0");
        let stop = Stop::default();
        unless_started(&car, &stop, &mut || {
            assert!(!stop.is_set());
            *car.ignition.lock().expect("the ignition") = Some(true);
            wait_until(&|| stop.is_set());
        });
    }

    #[test]
    fn work_that_ends_by_itself_is_not_stopped() {
        let car = FakeCar::with("aio-v1.2.0");
        let stop = Stop::default();
        unless_started(&car, &stop, &mut || {
            thread::sleep(Duration::from_millis(600));
        });
        assert!(!stop.is_set());
    }
}
