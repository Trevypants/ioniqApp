//! Ties the rules together: what happens by itself, what a tap does, and what the page shows.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use serde_json::{Value, json};

use crate::car::Car;
use crate::install::{How, Installer, how_it_ended};
use crate::look::{Drive, is_time, look, repay_hotspot, unless_started};
use crate::manifest::Manifest;
use crate::store::{Place, State, Store};
use crate::text;
use crate::version::Version;
use crate::web::{Stop, Trouble, Web};

/// What goes on now.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Doing {
    Idle,
    Looking,
    Installing,
}

/// What is only known while the program runs.
#[derive(Debug)]
struct Now {
    doing: Doing,
    /// How the last thing ended.
    note: String,
    good: bool,
    stop: Stop,
    drive: Drive,
    /// How many times the car gave no answer while the result of an installation waits for one.
    silent: u8,
}

/// After about two minutes the result is only shown on the page.
const SILENT: u8 = 24;

pub struct App {
    car: Arc<dyn Car>,
    web: Box<dyn Web + Send + Sync>,
    store: Store,
    installer: Installer,
    /// Seconds since 1970.
    clock: fn() -> u64,
    now: Mutex<Now>,
}

impl App {
    #[must_use]
    pub fn new(
        car: Arc<dyn Car>,
        web: Box<dyn Web + Send + Sync>,
        store: Store,
        installer: Installer,
        clock: fn() -> u64,
    ) -> Self {
        let now = Mutex::new(Now {
            doing: Doing::Idle,
            note: String::new(),
            good: true,
            stop: Stop::default(),
            drive: Drive::default(),
            silent: 0,
        });
        Self {
            car,
            web,
            store,
            installer,
            clock,
            now,
        }
    }

    fn now(&self) -> MutexGuard<'_, Now> {
        self.now.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn end(&self, note: String, good: bool) {
        let mut now = self.now();
        now.doing = Doing::Idle;
        now.note = note;
        now.good = good;
    }

    /// Changes the facts that are kept. What cannot be written down is asked or told again after a restart.
    fn keep(&self, change: &dyn Fn(&mut State)) {
        self.store.change(change).unwrap_or_default();
    }

    /// The package that can be installed: if it is newer than what is in the car, or if only a part of it is in there.
    fn offer(&self) -> Option<Manifest> {
        let installed = self.car.installed().version;
        let unfinished = self.store.state().unfinished;
        self.store.kept(Place::Ready).filter(|ready| {
            Some(ready.version) > installed || Some(ready.version.to_string()) == unfinished
        })
    }

    /// Everything that the page shows.
    #[must_use]
    pub fn view(&self) -> Value {
        let state = self.store.state();
        let (doing, note, good) = {
            let now = self.now();
            (now.doing, now.note.clone(), now.good)
        };
        let why_not = match self.car.parked() {
            Some(true) => "",
            Some(false) => text::PARK_FIRST,
            None => text::PARKED_UNKNOWN,
        };
        let ready = self.offer().map(|ready| {
            json!({"version": ready.version.short(), "notes": ready.notes, "tried": state.tried})
        });
        json!({
            "version": self.car.installed().version.map(|version| version.short()),
            "looked": state.looked,
            "auto": state.auto,
            "doing": match doing {
                Doing::Idle => "idle",
                Doing::Looking => "looking",
                Doing::Installing => "installing",
            },
            "note": note,
            "good": good,
            "ready": ready,
            "before": self.store.kept(Place::Before).map(|before| before.version.short()),
            "can_install": doing == Doing::Idle && why_not.is_empty(),
            "why_not": why_not,
        })
    }

    /// Switches looking by itself on or off.
    pub fn set_auto(&self, on: bool) {
        self.keep(&|state| state.auto = on);
    }

    /// Stops looking.
    pub fn stop(&self) {
        self.now().stop.set();
    }

    /// Looks for a new version and fetches it. `asked`: the driver did, and looks at the page.
    pub fn look(&self, asked: bool) {
        let stop = Stop::default();
        {
            let mut now = self.now();
            if now.doing != Doing::Idle {
                return;
            }
            now.doing = Doing::Looking;
            now.note.clear();
            now.stop = stop.clone();
        }
        if !asked {
            let now = (self.clock)();
            self.keep(&|state| state.attempted = Some(now));
        }
        let mut result = Err(Trouble::Stopped);
        let mut work = || result = look(&*self.car, &*self.web, &self.store, &stop, (self.clock)());
        if asked {
            work();
        } else {
            unless_started(&*self.car, &stop, &mut work);
        }
        eprintln!("looked: {result:?}");
        match result {
            Ok(_) if asked => {
                let found = self.offer().map(|offer| offer.version);
                self.told(found);
                self.end(text::found(found), true);
            }
            Err(trouble) if asked => self.end(text::trouble(trouble).to_owned(), false),
            _ => self.end(String::new(), true),
        }
    }

    fn told(&self, version: Option<Version>) {
        self.keep(&|state| state.told = version.map(|version| version.to_string()));
    }

    /// Starts the installation of the package at `place`.
    pub fn install(&self, place: Place) {
        // Held until the end, so that a second tap finds the installation running
        let mut now = self.now();
        if now.doing != Doing::Idle {
            return;
        }
        let begun = self.installer.begin(&*self.car, &self.store, place);
        eprintln!("install {place:?}: {begun:?}");
        match begun {
            Ok(()) => now.doing = Doing::Installing,
            Err(refused) => {
                text::refused(refused).clone_into(&mut now.note);
                now.good = false;
            }
        }
    }

    /// Does what happens by itself. Called every few seconds.
    pub fn tick(&self) {
        let ignition = self.car.ignition();
        if self.store.state().wanted.is_some() {
            self.follow_installation(ignition);
            return;
        }
        self.repay_hotspot();
        if ignition == Some(true) {
            self.tell();
        }
        let ended = self
            .now()
            .drive
            .ended(ignition, || self.car.phone_connected());
        if ended && is_time((self.clock)(), &self.store.state()) {
            self.look(false);
        }
    }

    fn repay_hotspot(&self) {
        if self.car.owed() == 0 {
            return;
        }
        // It takes up to a minute, and nobody may look meanwhile
        let idle = {
            let mut now = self.now();
            let idle = now.doing == Doing::Idle;
            if idle {
                now.doing = Doing::Looking;
            }
            idle
        };
        if idle {
            repay_hotspot(&*self.car);
            self.now().doing = Doing::Idle;
        }
    }

    /// The installation may have been started by this program before the restart, or by the one that it replaced.
    fn follow_installation(&self, ignition: Option<bool>) {
        // A tap holds this until its installer runs
        let mut now = self.now();
        if self.installer.is_running() {
            now.doing = Doing::Installing;
            return;
        }
        // Until the car answers that, it cannot show a message either, and the driver would never hear how it ended
        if ignition.is_none() && now.silent < SILENT {
            now.silent += 1;
            return;
        }
        now.silent = 0;
        let ended = how_it_ended(&*self.car, &self.store);
        eprintln!("installed: {ended:?}");
        now.doing = Doing::Idle;
        now.note = ended.map_or_default(text::ended);
        now.good = ended.is_none_or(|ended| ended.how == How::Complete);
        drop(now);
        if let Some(ended) = ended {
            self.car.message(&text::ended(ended));
        }
    }

    /// One message for each new version.
    fn tell(&self) {
        let told = self.store.state().told;
        let news = self
            .offer()
            .filter(|offer| Some(offer.version.to_string()) != told);
        if let Some(offer) = news {
            self.told(Some(offer.version));
            self.car.message(&text::ready(offer.version));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::car::{Installed, Radio};
    use crate::install::Refused;
    use crate::testing::{FakeCar, NOW, Running, Setup, release};
    use std::fs;

    fn did(app: &Running) -> Vec<String> {
        app.car.did()
    }

    fn ignition(app: &Running, on: bool) {
        *app.car.ignition.lock().expect("the ignition") = Some(on);
    }

    fn note(app: &App) -> Value {
        app.view()["note"].clone()
    }

    #[test]
    fn at_first_the_page_shows_the_version_in_the_car() {
        let app = Setup::new(&[]).app();
        assert_eq!(
            app.view(),
            json!({
                "version": "1.2.0", "looked": null, "auto": true, "doing": "idle", "note": "", "good": true,
                "ready": null, "before": null, "can_install": true, "why_not": "",
            })
        );
    }

    #[test]
    fn a_tap_looks_and_the_page_shows_what_is_new() {
        let mut setup = Setup::new(&["aio-v1.2.0", "aio-v1.3.0"]);
        setup.github.change(|one| one["prerelease"] = true.into());
        let app = setup.app();
        app.look(true);
        let view = app.view();
        assert_eq!(
            view["ready"],
            json!({"version": "1.3.0", "notes": "What is new in aio-v1.3.0", "tried": false})
        );
        assert_eq!(view["note"], "Version 1.3.0 is ready to install.");
        assert_eq!(view["looked"], NOW);
        assert_eq!(view["doing"], "idle");
        ignition(&app, true);
        app.tick();
        assert!(
            !did(&app).iter().any(|what| what.starts_with("message")),
            "the page told it already"
        );
    }

    #[test]
    fn a_trouble_is_shown() {
        let mut setup = Setup::new(&[]);
        setup.github.fail_at(0, Trouble::Clock);
        let app = setup.app();
        app.look(true);
        assert_eq!(note(&app), text::trouble(Trouble::Clock));
        assert_eq!(app.view()["good"], false);
    }

    #[test]
    fn a_car_without_a_version_says_so() {
        let setup = Setup {
            car: FakeCar::with("aio-test"),
            ..Setup::new(&[])
        };
        let app = setup.app();
        assert_eq!(app.view()["version"], Value::Null);
    }

    #[test]
    fn after_a_drive_it_looks_and_tells_at_the_next_start() {
        let app = Setup::new(&["aio-v1.3.0"]).app();
        app.tick();
        assert_eq!(did(&app), Vec::<String>::new(), "not driven yet");
        ignition(&app, true);
        app.tick();
        ignition(&app, false);
        app.tick();
        assert_eq!(did(&app), ["join Work", "join Home", "hotspot"]);
        app.tick();
        ignition(&app, true);
        app.tick();
        app.tick();
        assert_eq!(
            did(&app)[3..],
            ["message Version 1.3.0 is ready. Open Updates to install it."]
        );
    }

    #[test]
    fn looking_by_itself_can_be_switched_off() {
        let app = Setup::new(&["aio-v1.3.0"]).app();
        app.set_auto(false);
        assert_eq!(app.view()["auto"], false);
        ignition(&app, true);
        app.tick();
        ignition(&app, false);
        app.tick();
        assert_eq!(did(&app), Vec::<String>::new());
        app.set_auto(true);
        assert_eq!(app.view()["auto"], true);
    }

    #[test]
    fn a_trouble_while_looking_by_itself_stays_quiet() {
        let setup = Setup {
            car: FakeCar {
                in_range: "Nowhere",
                ..FakeCar::with("aio-v1.2.0")
            },
            ..Setup::new(&[])
        };
        let app = setup.app();
        app.look(false);
        assert_eq!(note(&app), "");
    }

    #[test]
    fn one_thing_at_a_time() {
        let app = Setup::new(&["aio-v1.3.0"]).app();
        app.now().doing = Doing::Looking;
        app.look(true);
        app.install(Place::Ready);
        assert_eq!(did(&app), Vec::<String>::new());
        assert_eq!(app.view()["doing"], "looking");
    }

    #[test]
    fn a_tap_on_stop_stops_looking() {
        let app = Setup::new(&[]).app();
        let stop = app.now().stop.clone();
        app.stop();
        assert!(stop.is_set());
        app.look(true);
        assert_eq!(
            note(&app),
            "You have the newest version.",
            "the next time starts afresh"
        );
    }

    #[test]
    fn an_older_package_is_not_offered() {
        let setup = Setup::new(&[]);
        setup.keep(Place::Ready, &release("aio-v1.1.0", &setup.signer));
        setup.keep(Place::Before, &release("aio-v1.0.0", &setup.signer));
        let app = setup.app();
        assert_eq!(app.view()["ready"], Value::Null);
        assert_eq!(app.view()["before"], "1.0.0");
    }

    #[test]
    fn a_tap_installs() {
        let setup = Setup::new(&[]);
        setup.keep(Place::Ready, &release("aio-v1.3.0", &setup.signer));
        let app = setup.app();
        app.install(Place::Ready);
        assert_eq!(app.view()["doing"], "installing");
        assert_eq!(app.view()["can_install"], false);

        // Its process is gone, and the version is still the older one
        app.tick();
        assert_eq!(app.view()["doing"], "idle");
        assert_eq!(
            note(&app),
            "Version 1.3.0 was not installed. You can install it again."
        );
        assert_eq!(app.view()["good"], false);
        assert_eq!(
            did(&app),
            ["message Version 1.3.0 was not installed. You can install it again."]
        );
    }

    #[test]
    fn a_refusal_is_shown() {
        let setup = Setup {
            car: FakeCar {
                parked: None,
                ..FakeCar::with("aio-v1.2.0")
            },
            ..Setup::new(&[])
        };
        let app = setup.app();
        assert_eq!(app.view()["can_install"], false);
        assert_eq!(
            app.view()["why_not"],
            "This car does not say yet when it is in P, so installing is off."
        );
        app.install(Place::Ready);
        assert_eq!(note(&app), text::refused(Refused::NotParked));
        assert_eq!(app.view()["good"], false);
    }

    #[test]
    fn while_driving_installing_is_off() {
        let car = FakeCar {
            parked: Some(false),
            ..FakeCar::with("aio-v1.2.0")
        };
        let app = Setup {
            car,
            ..Setup::new(&[])
        }
        .app();
        assert_eq!(app.view()["can_install"], false);
        assert_eq!(app.view()["why_not"], "Put the car in P to install.");
    }

    #[test]
    fn an_installation_whose_package_is_gone_is_forgotten_quietly() {
        let setup = Setup::new(&[]);
        setup
            .store()
            .change(&|state| state.wanted = Some("aio-v1.3.0".into()))
            .expect("saved");
        let app = setup.app();
        app.tick();
        assert_eq!(app.view()["note"], "");
        assert_eq!(did(&app), Vec::<String>::new());
    }

    #[test]
    fn an_installation_that_was_cut_off_can_be_repeated() {
        let setup = Setup::new(&["aio-v1.2.0", "aio-v1.3.0"]);
        setup.keep(Place::Ready, &release("aio-v1.3.0", &setup.signer));
        setup.keep(Place::Current, &release("aio-v1.2.0", &setup.signer));
        *setup.car.installed.lock().expect("the versions") = Installed {
            version: Version::parse("aio-v1.3.0"),
            ioniq_tools: "v2.8.66".into(),
            addiocable: "car-v1".into(),
        };
        let store = setup.store();
        store
            .change(&|state| state.wanted = Some("aio-v1.3.0".into()))
            .expect("saved");
        let app = setup.app();
        app.tick();
        assert_eq!(app.view()["good"], false);
        assert_eq!(app.view()["ready"]["version"], "1.3.0");
        app.look(true);
        assert_eq!(app.view()["note"], "Version 1.3.0 is ready to install.");
        let current = app.store.kept(Place::Current).expect("the way back");
        assert_eq!(current.version.to_string(), "aio-v1.2.0");
    }

    #[test]
    fn how_it_ended_waits_until_the_car_can_show_it() {
        let setup = Setup::new(&[]);
        setup.keep(Place::Ready, &release("aio-v1.3.0", &setup.signer));
        *setup.car.ignition.lock().expect("the ignition") = None;
        setup
            .store()
            .change(&|state| state.wanted = Some("aio-v1.3.0".into()))
            .expect("saved");
        let app = setup.app();
        app.tick();
        assert_eq!(did(&app), Vec::<String>::new());
        ignition(&app, true);
        app.tick();
        assert_eq!(did(&app).len(), 1);
    }

    #[test]
    fn a_car_that_never_answers_does_not_hold_it_up_for_ever() {
        let setup = Setup::new(&[]);
        setup.keep(Place::Ready, &release("aio-v1.3.0", &setup.signer));
        *setup.car.ignition.lock().expect("the ignition") = None;
        setup
            .store()
            .change(&|state| state.wanted = Some("aio-v1.3.0".into()))
            .expect("saved");
        let app = setup.app();
        (0..24).for_each(|_| app.tick());
        assert_eq!(app.view()["note"], "");
        app.tick();
        let note = "Version 1.3.0 was not installed. You can install it again.";
        assert_eq!(app.view()["note"], note);
    }

    #[test]
    fn a_full_disk_does_not_repeat_the_message() {
        let setup = Setup::new(&[]);
        setup.keep(Place::Ready, &release("aio-v1.3.0", &setup.signer));
        *setup.car.ignition.lock().expect("the ignition") = Some(true);
        let app = setup.app();
        fs::create_dir(app.folder.path().join("updates/state.json.new")).expect("in the way");
        app.tick();
        app.tick();
        assert_eq!(did(&app).len(), 1);
    }

    #[test]
    fn a_look_that_failed_is_not_repeated_at_the_next_stop() {
        let setup = Setup {
            car: FakeCar {
                in_range: "Nowhere",
                ..FakeCar::with("aio-v1.2.0")
            },
            ..Setup::new(&[])
        };
        let app = setup.app();
        for _ in 0..3 {
            ignition(&app, true);
            app.tick();
            ignition(&app, false);
            app.tick();
        }
        assert_eq!(did(&app), ["join Work", "join Home", "hotspot"]);
    }

    #[test]
    fn a_hotspot_that_an_earlier_run_left_off_comes_back() {
        let app = Setup::new(&[]).app();
        *app.car.changed.lock().expect("the radio") = Some(Radio::Off);
        app.car.set_owed(3);
        app.tick();
        app.tick();
        assert_eq!(did(&app), ["hotspot"]);
        app.car.set_owed(3);
        app.now().doing = Doing::Looking;
        app.tick();
        assert_eq!(did(&app), ["hotspot"], "the one that looks does it");
    }

    #[test]
    fn a_program_that_starts_during_an_installation_waits_for_its_end() {
        let setup = Setup::new(&[]);
        setup.keep(Place::Ready, &release("aio-v1.2.0", &setup.signer));
        setup
            .store()
            .change(&|state| state.wanted = Some("aio-v1.2.0".into()))
            .expect("saved");
        let process = setup.folder.path().join("proc/9");
        fs::create_dir(&process).expect("made");
        fs::write(process.join("cmdline"), b"/bin/sh\0/x/payload.sh\0").expect("written");
        let app = setup.app();
        app.tick();
        assert_eq!(app.view()["doing"], "installing");
        assert!(app.folder.path().exists());
        fs::remove_dir_all(process).expect("removed");
        let work = app.store.work();
        fs::create_dir_all(&work).expect("made");
        fs::write(work.join("collect"), "1\n").expect("written");
        app.tick();
        assert_eq!(app.view()["doing"], "idle");
        assert_eq!(note(&app), "Version 1.2.0 is installed.");
        assert_eq!(app.view()["good"], true);
    }
}
