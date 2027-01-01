//! Starting an installation, and finding out afterwards how it ended.

use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::Duration;

use crate::car::Car;
use crate::package::{self, Problem};
use crate::store::{Place, Store, room_needed};
use crate::version::Version;

/// The name of the copy that installs. The add-on itself is replaced meanwhile.
const COPY: &str = "updater-install";
/// Left next to the unpacked package by an installer that gave up. The versions alone do not always show that.
const FAILED: &str = "failed";
/// Left there by addioCable's installer, the last one, after everything else. Its file with the version comes first.
const DONE: &str = "collect";

/// Why an installation did not start.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refused {
    /// The car moves, or does not say that it stands still.
    NotParked,
    /// There is no such package.
    Nothing,
    /// Another installation runs, perhaps from a USB stick.
    Running,
    NoRoom,
    /// The package is not what was published any more.
    Damaged,
    /// The car's storage does not work.
    Storage,
}

impl From<Problem> for Refused {
    fn from(problem: Problem) -> Self {
        match problem {
            Problem::Damaged => Self::Damaged,
            Problem::Storage => Self::Storage,
        }
    }
}

/// How an installation ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum How {
    Complete,
    /// IONIQ Tools and the add-ons are new, addioCable is not, or not all of it.
    Partly,
    /// It was interrupted, or the installer refused this car.
    NotInstalled,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Ended {
    pub version: Version,
    pub how: How,
}

/// Runs the installers of a package.
#[derive(Clone, Debug)]
pub struct Installer {
    /// `/proc`
    pub processes: PathBuf,
    /// A folder that is empty after a restart.
    pub run: PathBuf,
    /// This program.
    pub program: PathBuf,
    /// The script that starts this add-on.
    pub start: PathBuf,
    /// How long the restart of the car may take.
    pub patience: Duration,
}

impl Installer {
    /// Checks everything once more, unpacks the package at `place`, and starts the installation beside this program.
    ///
    /// # Errors
    ///
    /// When it did not start. Nothing in the car has changed then.
    pub fn begin(&self, car: &dyn Car, store: &Store, place: Place) -> Result<(), Refused> {
        if car.parked() != Some(true) {
            return Err(Refused::NotParked);
        }
        let wanted = store.kept(place).ok_or(Refused::Nothing)?.version;
        if self.is_running() {
            return Err(Refused::Running);
        }
        // Unpacking takes a while, and the car can be driven off meanwhile
        let still_parked = || {
            if car.parked() == Some(true) {
                Ok(())
            } else {
                Err(Refused::NotParked)
            }
        };
        let copy = self.run.join(COPY);
        has_room(store.unpacked_size(place), store.room())
            .and_then(|()| store.unpack(place).map_err(Refused::from))
            .and_then(|work| still_parked().map(|()| work))
            .and_then(|work| {
                // A program that runs cannot be written over, but it can be removed
                fs::remove_file(&copy).unwrap_or_default();
                let started = fs::copy(&self.program, &copy).and_then(|_| {
                    remember(store, Some(wanted));
                    Command::new(&copy)
                        .arg("install")
                        .arg(work)
                        .stdin(Stdio::null())
                        .spawn()
                });
                started.map(|_| ()).or(Err(Refused::Storage))
            })
            .inspect_err(|refused| {
                remember(store, None);
                package::clear(&store.work()).unwrap_or_default();
                if *refused == Refused::Damaged {
                    store.forget(place);
                }
            })
    }

    /// Does any process install a package now?
    #[must_use]
    pub fn is_running(&self) -> bool {
        let processes = fs::read_dir(&self.processes)
            .into_iter()
            .flatten()
            .flatten();
        processes
            .filter_map(|process| fs::read(process.path().join("cmdline")).ok())
            .any(|command| {
                let mut words = command.split(|byte| *byte == 0);
                words.any(|word| {
                    word.ends_with(b"/payload.sh") || word.ends_with(b"/updater-install")
                })
            })
    }

    /// Runs the package's own installer. It restarts the car's screen, so this only returns if something went wrong.
    pub fn install(&self, work: &Path) {
        let log = File::create(self.run.join("updater-install.log"));
        let ended = log
            .and_then(|log| log.try_clone().map(|errors| (log, errors)))
            .and_then(|(log, errors)| {
                Command::new("/bin/sh")
                    .arg(work.join("payload.sh"))
                    .arg(work)
                    .stdin(Stdio::null())
                    .stdout(log)
                    .stderr(errors)
                    .status()
            });
        if ended.is_ok_and(|status| status.success()) {
            thread::sleep(self.patience);
        } else {
            File::create(work.join(FAILED)).ok();
        }
        Command::new("/bin/sh")
            .arg(&self.start)
            .arg("start")
            .status()
            .ok();
    }
}

fn has_room(unpacked: Result<u64, Problem>, free: u64) -> Result<(), Refused> {
    if room_needed(0, unpacked?) > free {
        Err(Refused::NoRoom)
    } else {
        Ok(())
    }
}

/// What cannot be written down is not known after the restart. That is no reason to stop.
fn remember(store: &Store, wanted: Option<Version>) {
    let wanted = wanted.map(|version| version.to_string());
    store
        .change(&|state| state.wanted.clone_from(&wanted))
        .unwrap_or_default();
}

/// Compares what is in the car with what was wanted. Tells it once, and puts the packages in order.
pub fn how_it_ended(car: &dyn Car, store: &Store) -> Option<Ended> {
    let wanted = store.state().wanted?;
    let package = [Place::Ready, Place::Before]
        .into_iter()
        .filter_map(|place| store.kept(place).map(|manifest| (place, manifest)))
        .find(|(_, manifest)| manifest.version.to_string() == wanted);
    let Some((place, manifest)) = package else {
        remember(store, None);
        return None;
    };
    let installed = car.installed();
    let left = |name: &str| store.work().join(name).exists();
    let first = !left(FAILED)
        && installed.version == Some(manifest.version)
        && installed.ioniq_tools == manifest.ioniq_tools;
    let second = left(DONE) && installed.addiocable == manifest.addiocable;
    let how = match (first, second) {
        (true, true) => How::Complete,
        (true, false) => How::Partly,
        (false, _) => How::NotInstalled,
    };
    let unfinished = (how != How::Complete).then_some(wanted);
    // Both at once: the power can go off between two
    store
        .change(&|state| {
            state.wanted = None;
            state.unfinished.clone_from(&unfinished);
        })
        .unwrap_or_default();
    if how == How::Complete {
        // If that fails there is no way back, and the new version works all the same
        store.installed(place).unwrap_or_default();
    }
    package::clear(&store.work()).unwrap_or_default();
    Some(Ended {
        version: manifest.version,
        how,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::car::Installed;
    use crate::testing::{Entry, FakeCar, Signer, release_with, wait_until};
    use std::os::unix::fs::PermissionsExt;
    use std::time::Instant;
    use tempfile::TempDir;

    struct Setup {
        folder: TempDir,
        car: FakeCar,
        store: Store,
        signer: Signer,
        installer: Installer,
    }

    impl Setup {
        fn new() -> Self {
            let folder = tempfile::tempdir().expect("a folder");
            let at = |name: &str| folder.path().join(name);
            for name in ["proc", "run"] {
                fs::create_dir(at(name)).expect("made");
            }
            let signer = Signer::new();
            let setup = Self {
                car: FakeCar::with("aio-v1.2.0"),
                store: Store::open(at("updates"), signer.public()).expect("a store"),
                installer: Installer {
                    processes: at("proc"),
                    run: at("run"),
                    program: at("updater"),
                    start: at("run.sh"),
                    patience: Duration::from_millis(50),
                },
                signer,
                folder,
            };
            setup.script("updater", "echo \"$@\" > started");
            setup.script("run.sh", "echo \"$@\" > again");
            setup
        }

        fn script(&self, name: &str, content: &str) {
            let path = self.folder.path().join(name);
            let folder = self.folder.path().display();
            fs::write(
                &path,
                format!("#!/bin/sh\ncd '{folder}' || exit 9\n{content}\n"),
            )
            .expect("written");
            fs::set_permissions(path, fs::Permissions::from_mode(0o755)).expect("a program");
        }

        fn publish(&self, place: Place, version: &str) {
            self.publish_with(place, version, b"#!/bin/sh\n");
        }

        fn publish_with(&self, place: Place, version: &str, payload: &[u8]) {
            let release =
                release_with(version, &self.signer, &[Entry::File("payload.sh", payload)]);
            let incoming = self.store.incoming().expect("a folder");
            fs::write(incoming.zip(), release.zip).expect("written");
            fs::write(incoming.json(), release.json).expect("written");
            fs::write(incoming.signature(), release.signature).expect("written");
            self.store.keep(place).expect("kept");
        }

        fn read(&self, name: &str) -> String {
            fs::read_to_string(self.folder.path().join(name)).unwrap_or_default()
        }

        fn begin(&self, place: Place) -> Result<(), Refused> {
            self.installer.begin(&self.car, &self.store, place)
        }

        fn wanted(&self) -> Option<String> {
            self.store.state().wanted
        }
    }

    #[test]
    fn a_tap_starts_a_copy_of_the_program() {
        let setup = Setup::new();
        setup.publish(Place::Ready, "aio-v1.3.0");
        assert_eq!(setup.begin(Place::Ready), Ok(()));
        wait_until(&|| !setup.read("started").is_empty());
        let work = setup.store.work();
        assert_eq!(
            setup.read("started"),
            format!("install {}\n", work.display())
        );
        assert!(work.join("payload.sh").exists());
        assert!(setup.folder.path().join("run/updater-install").exists());
        assert_eq!(setup.wanted().as_deref(), Some("aio-v1.3.0"));
    }

    #[test]
    fn nothing_starts_unless_the_car_surely_stands_still() {
        let mut setup = Setup::new();
        setup.publish(Place::Ready, "aio-v1.3.0");
        for parked in [None, Some(false)] {
            setup.car.parked = parked;
            assert_eq!(setup.begin(Place::Ready), Err(Refused::NotParked));
        }
        assert_eq!(setup.wanted(), None);
        assert!(!setup.store.work().exists());
    }

    #[test]
    fn nothing_starts_without_a_package() {
        let setup = Setup::new();
        assert_eq!(setup.begin(Place::Ready), Err(Refused::Nothing));
        assert_eq!(setup.begin(Place::Before), Err(Refused::Nothing));
    }

    #[test]
    fn nothing_starts_while_another_installation_runs() {
        let setup = Setup::new();
        setup.publish(Place::Ready, "aio-v1.3.0");
        let process = setup.folder.path().join("proc/123");
        fs::create_dir(&process).expect("made");
        for (command, running) in [
            (
                &b"/bin/sh\0/media/usb/sda1/payload.sh\0/media/usb/sda1\0"[..],
                true,
            ),
            (b"/run/updater-install\0install\0/rw_data/x\0", true),
            (b"/rw_data/ioniqapp/addons/updater/updater\0serve\0", false),
            (b"", false),
        ] {
            fs::write(process.join("cmdline"), command).expect("written");
            assert_eq!(setup.installer.is_running(), running, "{command:?}");
        }
        fs::write(process.join("cmdline"), b"sh\0/x/payload.sh\0").expect("written");
        assert_eq!(setup.begin(Place::Ready), Err(Refused::Running));
    }

    #[test]
    fn a_package_that_was_changed_is_refused() {
        let setup = Setup::new();
        setup.publish(Place::Ready, "aio-v1.3.0");
        let zip = setup.folder.path().join("updates/ready/package.zip");
        fs::write(zip, b"something else").expect("written");
        assert_eq!(setup.begin(Place::Ready), Err(Refused::Damaged));
        assert_eq!(setup.wanted(), None);
        assert!(
            setup.store.kept(Place::Ready).is_none(),
            "it is fetched again"
        );
    }

    #[test]
    fn nothing_starts_when_the_car_drives_off_while_unpacking() {
        let setup = Setup::new();
        setup.publish(Place::Ready, "aio-v1.3.0");
        *setup.car.parked_for.lock().expect("a number") = 1;
        assert_eq!(setup.begin(Place::Ready), Err(Refused::NotParked));
        assert_eq!(setup.wanted(), None);
        assert!(!setup.store.work().exists());
        assert!(setup.store.kept(Place::Ready).is_some());
    }

    #[test]
    fn a_program_that_cannot_start_is_told() {
        let setup = Setup::new();
        setup.publish(Place::Ready, "aio-v1.3.0");
        let program = setup.folder.path().join("updater");
        fs::set_permissions(&program, fs::Permissions::from_mode(0o644)).expect("no program");
        assert_eq!(setup.begin(Place::Ready), Err(Refused::Storage));
        assert_eq!(setup.wanted(), None);
        fs::remove_file(program).expect("removed");
        assert_eq!(setup.begin(Place::Ready), Err(Refused::Storage));
    }

    #[test]
    fn storage_and_damage_are_told_apart() {
        assert_eq!(Refused::from(Problem::Storage), Refused::Storage);
        assert_eq!(Refused::from(Problem::Damaged), Refused::Damaged);
    }

    #[test]
    fn room_is_asked_before_unpacking() {
        assert_eq!(has_room(Ok(10), 10 + 100 * 1024 * 1024), Ok(()));
        assert_eq!(
            has_room(Ok(11), 10 + 100 * 1024 * 1024),
            Err(Refused::NoRoom)
        );
        assert_eq!(
            has_room(Err(Problem::Damaged), u64::MAX),
            Err(Refused::Damaged)
        );
    }

    #[test]
    fn runs_the_installer_of_the_package() {
        let setup = Setup::new();
        setup.script(
            "payload.sh",
            "echo \"$@\" > installed; echo out; echo err >&2",
        );
        setup.installer.install(setup.folder.path());
        assert_eq!(
            setup.read("installed"),
            format!("{}\n", setup.folder.path().display())
        );
        assert_eq!(setup.read("run/updater-install.log"), "out\nerr\n");
        assert_eq!(
            setup.read("again"),
            "start\n",
            "the car did not restart, so the add-on is started again"
        );
    }

    #[test]
    fn waits_for_the_restart_only_if_the_installer_ended_well() {
        let mut setup = Setup::new();
        setup.installer.patience = Duration::from_millis(400);
        for (content, waits) in [("exit 0", true), ("exit 1", false)] {
            setup.script("payload.sh", content);
            let begin = Instant::now();
            setup.installer.install(setup.folder.path());
            assert_eq!(
                begin.elapsed() >= setup.installer.patience,
                waits,
                "{content}"
            );
        }
    }

    #[test]
    fn without_a_log_nothing_is_installed() {
        let setup = Setup::new();
        setup.script("payload.sh", "echo yes > installed");
        fs::remove_dir(setup.folder.path().join("run")).expect("removed");
        setup.installer.install(setup.folder.path());
        assert_eq!(setup.read("installed"), "");
        assert_eq!(setup.read("again"), "start\n");
    }

    fn after(setup: &Setup, version: &str, tools: &str, addiocable: &str) -> Option<Ended> {
        *setup.car.installed.lock().expect("the versions") = Installed {
            version: Version::parse(version),
            ioniq_tools: tools.into(),
            addiocable: addiocable.into(),
        };
        fs::create_dir_all(setup.store.work()).expect("made");
        fs::write(setup.store.work().join("collect"), "1\n").expect("written");
        ended(setup)
    }

    fn ended(setup: &Setup) -> Option<Ended> {
        setup
            .store
            .change(&|state| state.wanted = Some("aio-v1.3.0".into()))
            .expect("saved");
        let ended = how_it_ended(&setup.car, &setup.store);
        assert_eq!(setup.wanted(), None, "it is told once");
        ended
    }

    #[test]
    fn after_the_restart_it_says_how_it_ended() {
        let wanted = Version::parse("aio-v1.3.0").expect("a version");
        for (version, tools, addiocable, how) in [
            ("aio-v1.3.0", "v2.8.66", "car-v1.2.104-1", How::Complete),
            ("aio-v1.3.0", "v2.8.66", "car-v1.2.100-1", How::Partly),
            ("aio-v1.3.0", "v2.8.60", "car-v1.2.104-1", How::NotInstalled),
            ("aio-v1.2.0", "v2.8.66", "car-v1.2.104-1", How::NotInstalled),
        ] {
            let setup = Setup::new();
            setup.publish(Place::Ready, "aio-v1.3.0");
            assert_eq!(
                after(&setup, version, tools, addiocable),
                Some(Ended {
                    version: wanted,
                    how
                })
            );
            let moved = setup.store.kept(Place::Current).is_some();
            assert_eq!(moved, how == How::Complete, "{how:?}");
        }
    }

    #[test]
    fn an_installer_that_gave_up_is_believed() {
        let setup = Setup::new();
        setup.publish(Place::Ready, "aio-v1.3.0");
        fs::create_dir(setup.store.work()).expect("made");
        setup.script("updates/work/payload.sh", "exit 1");
        setup.installer.install(&setup.store.work());
        let ended = after(&setup, "aio-v1.3.0", "v2.8.66", "car-v1.2.104-1").expect("an end");
        assert_eq!(ended.how, How::NotInstalled);
        assert!(!setup.store.work().exists());
    }

    #[test]
    fn new_versions_without_the_last_mark_are_a_part() {
        let setup = Setup::new();
        setup.publish(Place::Ready, "aio-v1.3.0");
        *setup.car.installed.lock().expect("the versions") =
            FakeCar::with("aio-v1.3.0").installed();
        assert_eq!(ended(&setup).expect("an end").how, How::Partly);
    }

    #[test]
    fn what_did_not_end_well_is_remembered_until_it_does() {
        let setup = Setup::new();
        setup.publish(Place::Ready, "aio-v1.3.0");
        after(&setup, "aio-v1.3.0", "v2.8.66", "car-v1").expect("an end");
        let unfinished = || setup.store.state().unfinished;
        assert_eq!(unfinished().as_deref(), Some("aio-v1.3.0"));
        after(&setup, "aio-v1.3.0", "v2.8.66", "car-v1.2.104-1").expect("an end");
        assert_eq!(unfinished(), None);
    }

    #[test]
    fn going_back_ends_in_the_same_way() {
        let setup = Setup::new();
        setup.publish(Place::Before, "aio-v1.3.0");
        setup.publish(Place::Current, "aio-v1.4.0");
        let ended = after(&setup, "aio-v1.3.0", "v2.8.66", "car-v1.2.104-1").expect("an end");
        assert_eq!(ended.how, How::Complete);
        let ready = setup.store.kept(Place::Ready).expect("the newer one");
        assert_eq!(ready.version.to_string(), "aio-v1.4.0");
    }

    #[test]
    fn without_an_installation_there_is_nothing_to_tell() {
        let setup = Setup::new();
        assert_eq!(how_it_ended(&setup.car, &setup.store), None);
        assert_eq!(
            after(&setup, "aio-v1.3.0", "", ""),
            None,
            "its package is gone"
        );
    }
}
