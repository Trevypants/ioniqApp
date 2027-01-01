//! What is kept in the car between two starts: the packages, and a few facts.

use std::fs::{self, File};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard, PoisonError};

use serde::{Deserialize, Serialize};

use crate::manifest::Manifest;
use crate::package::{self, Problem};

/// Stays free when a package is installed: the installers keep older files for a while.
const SPARE: u64 = 100 * 1024 * 1024;

/// Which package.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Place {
    /// Fetched, not installed yet.
    Ready,
    /// The one that is in the car.
    Current,
    /// The one that was in the car before: the way back.
    Before,
}

impl Place {
    const fn folder(self) -> &'static str {
        match self {
            Self::Ready => "ready",
            Self::Current => "current",
            Self::Before => "before",
        }
    }
}

/// A few facts that outlive a restart.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct State {
    /// Looks for updates by itself.
    pub auto: bool,
    /// When it last looked with success, in seconds since 1970.
    pub looked: Option<u64>,
    /// When it last began to look by itself.
    pub attempted: Option<u64>,
    /// The newest version worked in the car already, says the owner.
    pub tried: bool,
    /// The version that the driver got a message about.
    pub told: Option<String>,
    /// The version that is being installed.
    pub wanted: Option<String>,
    /// The version whose installation did not end well. The car may hold a part of it.
    pub unfinished: Option<String>,
}

impl Default for State {
    fn default() -> Self {
        Self {
            auto: true,
            looked: None,
            attempted: None,
            tried: false,
            told: None,
            wanted: None,
            unfinished: None,
        }
    }
}

/// The three files of one package.
#[derive(Debug)]
pub struct Files(PathBuf);

impl Files {
    #[must_use]
    pub fn zip(&self) -> PathBuf {
        self.0.join("package.zip")
    }

    #[must_use]
    pub fn json(&self) -> PathBuf {
        self.0.join("update.json")
    }

    #[must_use]
    pub fn signature(&self) -> PathBuf {
        self.0.join("update.json.sig")
    }

    /// What is kept must still be there after the power went off.
    fn sync(&self) -> io::Result<()> {
        let files = [self.zip(), self.json(), self.signature()];
        files
            .iter()
            .try_for_each(|file| File::open(file).and_then(|file| file.sync_all()))
    }

    fn manifest(&self, key: &[u8; 32]) -> Option<Manifest> {
        let json = fs::read(self.json()).ok()?;
        let signature = fs::read(self.signature()).unwrap_or_default();
        Manifest::verify(&json, &signature, key).ok()
    }

    /// The signed file, if the zip next to it is the one it is about.
    fn checked(&self, key: &[u8; 32]) -> Result<Manifest, Problem> {
        let manifest = self.manifest(key).ok_or(Problem::Damaged)?;
        package::check(&self.zip(), manifest.size, &manifest.sha256).map(|()| manifest)
    }
}

/// The folder in the car.
#[derive(Debug)]
pub struct Store {
    base: PathBuf,
    key: [u8; 32],
    /// Kept here too: a fact that cannot be written down must still hold as long as the program runs.
    state: Mutex<State>,
}

impl Store {
    /// Opens it, makes it if needed, and removes what an interrupted run left behind.
    ///
    /// # Errors
    ///
    /// When the folder cannot be used.
    pub fn open(base: PathBuf, key: [u8; 32]) -> Result<Self, Problem> {
        let state = fs::read(base.join("state.json"))
            .ok()
            .and_then(|json| serde_json::from_slice(&json).ok())
            .unwrap_or_default();
        let state = Mutex::new(state);
        let store = Self { base, key, state };
        fs::create_dir_all(&store.base)
            .or(Err(Problem::Storage))
            .and_then(|()| package::clear(&store.base.join("incoming")))
            .and_then(|()| {
                // While an installation is wanted, its installer may still be reading there
                if store.state().wanted.is_some() {
                    Ok(())
                } else {
                    package::clear(&store.work())
                }
            })
            .map(|()| store)
    }

    /// An empty place for a package that is being fetched.
    ///
    /// # Errors
    ///
    /// When it cannot be made.
    pub fn incoming(&self) -> Result<Files, Problem> {
        let folder = self.base.join("incoming");
        package::clear(&folder)
            .and_then(|()| fs::create_dir(&folder).or(Err(Problem::Storage)))
            .map(|()| Files(folder))
    }

    /// Forgets a package that was not fetched completely.
    pub fn discard(&self) {
        // If this fails, the next start removes it
        package::clear(&self.base.join("incoming")).unwrap_or_default();
    }

    /// The content of a signed file, if our release job signed it.
    #[must_use]
    pub fn read(&self, json: &[u8], signature: &[u8]) -> Option<Manifest> {
        Manifest::verify(json, signature, &self.key).ok()
    }

    /// Checks what was fetched and keeps it at `place`. Otherwise it is removed, and the older package stays.
    ///
    /// # Errors
    ///
    /// When it is not what was published, or cannot be stored.
    pub fn keep(&self, place: Place) -> Result<(), Problem> {
        let incoming = Files(self.base.join("incoming"));
        incoming
            .checked(&self.key)
            .and_then(|_| incoming.sync().or(Err(Problem::Storage)))
            .and_then(|()| replace(&incoming.0, &self.base.join(place.folder())))
            .or_else(|problem| package::clear(&incoming.0).and(Err(problem)))
    }

    /// What the signed file of the package at `place` says.
    #[must_use]
    pub fn kept(&self, place: Place) -> Option<Manifest> {
        self.files(place).manifest(&self.key)
    }

    /// How many bytes the package at `place` needs when it is unpacked.
    ///
    /// # Errors
    ///
    /// When there is none that can be read.
    pub fn unpacked_size(&self, place: Place) -> Result<u64, Problem> {
        package::unpacked_size(&self.files(place).zip())
    }

    /// Checks the package at `place` again and unpacks it.
    ///
    /// # Errors
    ///
    /// When it is not what was published any more, or there is no room.
    pub fn unpack(&self, place: Place) -> Result<PathBuf, Problem> {
        let files = self.files(place);
        files
            .checked(&self.key)
            .and_then(|_| package::unpack(&files.zip(), &self.work()))
            .map(|()| self.work())
    }

    /// The package at `place` was installed. The one that it replaced stays: as the way back, or after going back as the
    /// one that can be installed again.
    ///
    /// # Errors
    ///
    /// When there is none at `place`, or it cannot be moved.
    pub fn installed(&self, place: Place) -> Result<(), Problem> {
        let other = if place == Place::Before {
            Place::Ready
        } else {
            Place::Before
        };
        let [new, current, old] = [place, Place::Current, other].map(|place| self.files(place).0);
        if !new.is_dir() {
            return Err(Problem::Storage);
        }
        // There is none when the last installation came from a stick. What is older than that is no way back
        package::clear(&old)
            .and_then(|()| {
                if current.is_dir() {
                    replace(&current, &old)
                } else {
                    Ok(())
                }
            })
            .and_then(|()| replace(&new, &current))
    }

    /// Removes the package at `place`, so that it is fetched again.
    pub fn forget(&self, place: Place) {
        package::clear(&self.files(place).0).unwrap_or_default();
    }

    /// Where packages are unpacked.
    #[must_use]
    pub fn work(&self) -> PathBuf {
        self.base.join("work")
    }

    #[must_use]
    pub fn state(&self) -> State {
        self.facts().clone()
    }

    fn facts(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Changes the facts, and writes them down, all or nothing. Until the program ends they hold in any case.
    ///
    /// # Errors
    ///
    /// When they cannot be stored.
    pub fn change(&self, change: &dyn Fn(&mut State)) -> Result<(), Problem> {
        // Held until they are written, so that nobody writes older ones over them
        let mut state = self.facts();
        change(&mut state);
        let new = self.base.join("state.json.new");
        serde_json::to_vec(&*state)
            .map_err(Into::into)
            .and_then(|json| {
                File::create(&new)
                    .and_then(|mut file| file.write_all(&json).and_then(|()| file.sync_all()))
            })
            .and_then(|()| fs::rename(&new, self.base.join("state.json")))
            .or(Err(Problem::Storage))
    }

    /// Free bytes. None if that cannot be found out.
    #[must_use]
    pub fn room(&self) -> u64 {
        rustix::fs::statvfs(&self.base).map_or(0, |disk| disk.f_bavail * disk.f_frsize)
    }

    fn files(&self, place: Place) -> Files {
        Files(self.base.join(place.folder()))
    }
}

/// How many free bytes an installation needs.
#[must_use]
pub const fn room_needed(zip: u64, unpacked: u64) -> u64 {
    zip + unpacked + SPARE
}

/// Puts a folder in the place of another one.
fn replace(from: &Path, to: &Path) -> Result<(), Problem> {
    package::clear(to).and_then(|()| fs::rename(from, to).or(Err(Problem::Storage)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::{Release, Signer, release};
    use std::fs;
    use tempfile::TempDir;

    struct Car {
        folder: TempDir,
        signer: Signer,
    }

    impl Car {
        fn new() -> Self {
            Self {
                folder: tempfile::tempdir().expect("a folder"),
                signer: Signer::new(),
            }
        }

        fn base(&self) -> PathBuf {
            self.folder.path().join("updates")
        }

        fn store(&self) -> Store {
            Store::open(self.base(), self.signer.public()).expect("a store")
        }
    }

    fn put(store: &Store, release: &Release) {
        let incoming = store.incoming().expect("a folder");
        fs::write(incoming.zip(), &release.zip).expect("written");
        fs::write(incoming.json(), &release.json).expect("written");
        fs::write(incoming.signature(), &release.signature).expect("written");
    }

    fn version(store: &Store, place: Place) -> Option<String> {
        store
            .kept(place)
            .map(|manifest| manifest.version.to_string())
    }

    #[test]
    fn a_new_store_is_empty() {
        let store = Car::new().store();
        assert_eq!(store.kept(Place::Ready), None);
        assert_eq!(store.kept(Place::Current), None);
        assert_eq!(store.state(), State::default());
        assert!(store.state().auto);
    }

    #[test]
    fn a_complete_package_is_kept_and_survives_a_restart() {
        let car = Car::new();
        put(&car.store(), &release("aio-v1.3.0", &car.signer));
        assert_eq!(
            car.store().keep(Place::Ready),
            Err(Problem::Damaged),
            "a start removes what is not finished"
        );
        let store = car.store();
        put(&store, &release("aio-v1.3.0", &car.signer));
        assert_eq!(store.keep(Place::Ready), Ok(()));
        assert_eq!(
            version(&car.store(), Place::Ready).as_deref(),
            Some("aio-v1.3.0")
        );
        assert_eq!(version(&car.store(), Place::Current), None);
    }

    #[test]
    fn a_newer_package_replaces_the_older_one() {
        let car = Car::new();
        let store = car.store();
        for name in ["aio-v1.3.0", "aio-v1.4.0"] {
            put(&store, &release(name, &car.signer));
            assert_eq!(store.keep(Place::Ready), Ok(()));
        }
        assert_eq!(version(&store, Place::Ready).as_deref(), Some("aio-v1.4.0"));
    }

    #[test]
    fn a_package_that_is_not_right_is_not_kept_and_the_older_one_stays() {
        let car = Car::new();
        let store = car.store();
        put(&store, &release("aio-v1.3.0", &car.signer));
        assert_eq!(store.keep(Place::Ready), Ok(()));

        let mut zip_changed = release("aio-v1.4.0", &car.signer);
        zip_changed.zip[40] ^= 1;
        let mut file_changed = release("aio-v1.4.0", &car.signer);
        file_changed.json[20] ^= 1;
        for bad in [
            zip_changed,
            file_changed,
            release("aio-v1.4.0", &Signer::new()),
        ] {
            put(&store, &bad);
            assert_eq!(store.keep(Place::Ready), Err(Problem::Damaged));
            assert_eq!(version(&store, Place::Ready).as_deref(), Some("aio-v1.3.0"));
            assert!(!car.base().join("incoming").exists());
        }
    }

    #[test]
    fn a_package_that_changed_while_it_was_kept_cannot_be_unpacked() {
        let car = Car::new();
        let store = car.store();
        put(&store, &release("aio-v1.3.0", &car.signer));
        assert_eq!(store.keep(Place::Ready), Ok(()));
        let work = store.unpack(Place::Ready).expect("unpacked");
        assert!(work.join("payload.sh").exists());

        fs::write(car.base().join("ready/package.zip"), b"something else").expect("written");
        assert_eq!(store.unpack(Place::Ready), Err(Problem::Damaged));
        assert_eq!(store.unpack(Place::Current), Err(Problem::Damaged));
    }

    /// Ready, current and before. A dash where there is none.
    fn all(store: &Store) -> [String; 3] {
        [Place::Ready, Place::Current, Place::Before].map(|place| {
            version(store, place).map_or("-".to_owned(), |name| name.replace("aio-v", ""))
        })
    }

    #[test]
    fn after_an_installation_the_older_package_is_the_way_back() {
        let car = Car::new();
        let store = car.store();
        for (place, name) in [(Place::Current, "aio-v1.3.0"), (Place::Ready, "aio-v1.4.0")] {
            put(&store, &release(name, &car.signer));
            assert_eq!(store.keep(place), Ok(()));
        }
        assert_eq!(store.installed(Place::Ready), Ok(()));
        assert_eq!(all(&store), ["-", "1.4.0", "1.3.0"]);
        assert_eq!(
            store.installed(Place::Ready),
            Err(Problem::Storage),
            "there is nothing to install"
        );
        assert_eq!(all(&store), ["-", "1.4.0", "1.3.0"]);

        assert_eq!(store.installed(Place::Before), Ok(()));
        assert_eq!(all(&store), ["1.4.0", "1.3.0", "-"], "after going back");
    }

    #[test]
    fn without_the_package_of_the_older_version_there_is_no_way_back() {
        let car = Car::new();
        let store = car.store();
        for (place, name) in [(Place::Before, "aio-v1.0.0"), (Place::Ready, "aio-v1.4.0")] {
            put(&store, &release(name, &car.signer));
            assert_eq!(store.keep(place), Ok(()));
        }
        assert_eq!(store.installed(Place::Ready), Ok(()));
        assert_eq!(all(&store), ["-", "1.4.0", "-"]);
    }

    #[test]
    fn the_state_is_kept() {
        let car = Car::new();
        let state = State {
            auto: false,
            looked: Some(1_800_000_000),
            attempted: Some(1_800_000_001),
            tried: true,
            unfinished: Some("aio-v1.2.0".into()),
            told: Some("aio-v1.3.0".into()),
            wanted: Some("aio-v1.3.0".into()),
        };
        assert_eq!(car.store().change(&|kept| *kept = state.clone()), Ok(()));
        assert_eq!(car.store().state(), state);
    }

    #[test]
    fn a_damaged_state_counts_as_a_new_one() {
        let car = Car::new();
        car.store();
        fs::write(car.base().join("state.json"), b"{\"auto\":fal").expect("written");
        assert_eq!(car.store().state(), State::default());
        fs::write(car.base().join("state.json"), b"{\"auto\":false}").expect("written");
        assert!(
            !car.store().state().auto,
            "a file of an older version is still read"
        );
    }

    #[test]
    fn leftovers_are_removed_at_the_start() {
        let car = Car::new();
        for name in ["incoming", "work"] {
            fs::create_dir_all(car.base().join(name)).expect("made");
        }
        car.store();
        assert!(!car.base().join("incoming").exists());
        assert!(!car.base().join("work").exists());
    }

    #[test]
    fn a_forgotten_package_is_gone() {
        let car = Car::new();
        let store = car.store();
        put(&store, &release("aio-v1.3.0", &car.signer));
        assert_eq!(store.keep(Place::Ready), Ok(()));
        store.forget(Place::Ready);
        assert_eq!(version(&store, Place::Ready), None);
    }

    #[test]
    fn what_an_installer_still_reads_stays() {
        let car = Car::new();
        let state = State {
            wanted: Some("aio-v1.3.0".into()),
            ..State::default()
        };
        car.store()
            .change(&|kept| *kept = state.clone())
            .expect("saved");
        fs::create_dir_all(car.base().join("work")).expect("made");
        car.store();
        assert!(car.base().join("work").exists());
    }

    #[test]
    fn storage_that_does_not_work_is_a_problem_and_not_a_crash() {
        let car = Car::new();
        fs::write(car.base(), b"a file where the folder should be").expect("written");
        assert!(Store::open(car.base(), car.signer.public()).is_err());

        let other = Car::new();
        let store = other.store();
        fs::remove_dir_all(other.base()).expect("removed");
        assert_eq!(
            store.change(&|state| state.auto = false),
            Err(Problem::Storage)
        );
        assert!(!store.state().auto, "it holds until the program ends");
        assert_eq!(store.room(), 0);
        fs::write(other.base(), b"a file where the folder should be").expect("written");
        assert_eq!(store.incoming().err(), Some(Problem::Storage));
    }

    #[test]
    fn says_how_much_room_there_is() {
        assert!(Car::new().store().room() > 1024 * 1024);
    }

    #[test]
    fn the_room_that_a_package_needs() {
        assert_eq!(room_needed(8, 25), 8 + 25 + SPARE);
    }
}
