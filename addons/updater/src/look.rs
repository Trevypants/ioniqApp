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

/// Has it been long enough? `now` is in seconds since 1970.
#[must_use]
pub fn is_time(now: u64, state: &State) -> bool {
    let waited = |looked: u64| {
        now.checked_sub(looked)
            .is_none_or(|ago| ago >= PAUSE_SECONDS)
    };
    state.auto && state.looked.is_none_or(waited)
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
        car.hotspot_back();
    } else {
        car.leave();
    }
    result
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
    let newer = listed.first().filter(|one| Some(one.version) > installed);
    newer
        .filter(|one| missing(Place::Ready, one.version))
        .map_or(Ok(()), |one| fetch(web, one, store, Place::Ready, stop))?;
    // The way back. The new version is worth having without it, so a trouble here does not count
    listed
        .iter()
        .filter(|one| Some(one.version) == installed && missing(Place::Current, one.version))
        .for_each(|one| fetch(web, one, store, Place::Current, stop).unwrap_or_default());
    let state = State {
        looked: Some(now),
        tried: newer.is_some_and(|one| one.accepted),
        ..store.state()
    };
    store.save(&state)?;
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
    use crate::testing::{FakeCar, FakeGithub, Signer, release};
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
            while !stop.is_set() {
                thread::sleep(Duration::from_millis(5));
            }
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
