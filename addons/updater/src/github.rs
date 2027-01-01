//! The releases on GitHub: which are there, and fetching one.

use std::cmp::Reverse;
use std::fs::{self, File};

use serde::Deserialize;

use crate::store::{Place, Store, room_needed};
use crate::version::Version;
use crate::web::{Stop, Trouble, Web};

const RELEASES: &str = "https://api.github.com/repos/Trevypants/ioniqApp/releases?per_page=30";
const LONGEST_TEXT: u64 = 4 * 1024 * 1024;
/// Our zip gets three times as large when it is unpacked. The real number is checked before installing.
const GROWS: u64 = 5;

#[derive(Deserialize)]
struct Release {
    tag_name: String,
    draft: bool,
    prerelease: bool,
    assets: Vec<Asset>,
}

#[derive(Deserialize)]
struct Asset {
    name: String,
    browser_download_url: String,
}

/// A release that can be installed from the car. What is in it is only known once its signed file was read.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Listed {
    pub version: Version,
    /// It worked in the car, says the owner.
    pub accepted: bool,
    zip: String,
    json: String,
    signature: String,
}

impl Listed {
    fn from(release: &Release) -> Option<Self> {
        let version = Version::parse(&release.tag_name).filter(|_| !release.draft)?;
        let address = |ending: &str| {
            let name = format!("{version}-{ending}");
            let found = release.assets.iter().find(|asset| asset.name == name);
            found.map(|asset| asset.browser_download_url.clone())
        };
        let addresses = (
            address("USB-Install.zip"),
            address("update.json"),
            address("update.json.sig"),
        );
        let (Some(zip), Some(json), Some(signature)) = addresses else {
            return None;
        };
        Some(Self {
            version,
            accepted: !release.prerelease,
            zip,
            json,
            signature,
        })
    }
}

/// The releases, the newest version first.
///
/// # Errors
///
/// When there is no sensible answer.
pub fn list(web: &dyn Web, stop: &Stop) -> Result<Vec<Listed>, Trouble> {
    let answer = text(web, RELEASES, stop)?;
    let releases: Vec<Release> = serde_json::from_slice(&answer).or(Err(Trouble::Odd))?;
    let mut listed: Vec<Listed> = releases.iter().filter_map(Listed::from).collect();
    listed.sort_by_key(|one| Reverse(one.version));
    Ok(listed)
}

/// Fetches a release, checks it, and keeps it at `place`.
///
/// # Errors
///
/// When something is wrong with it or with the way to it. Nothing of it is left then.
pub fn fetch(
    web: &dyn Web,
    listed: &Listed,
    store: &Store,
    place: Place,
    stop: &Stop,
) -> Result<(), Trouble> {
    let json = text(web, &listed.json, stop)?;
    let signature = text(web, &listed.signature, stop)?;
    let manifest = store
        .read(&json, &signature)
        .filter(|manifest| manifest.version == listed.version)
        .ok_or(Trouble::NotOurs)?;
    enough(
        store.room(),
        room_needed(manifest.size, manifest.size * GROWS),
    )?;
    let incoming = store.incoming()?;
    fs::write(incoming.json(), &json)
        .and_then(|()| fs::write(incoming.signature(), &signature))
        .and_then(|()| File::create(incoming.zip()))
        .or(Err(Trouble::Storage))
        .and_then(|mut zip| web.get(&listed.zip, manifest.size, stop, &mut zip))
        .and_then(|()| store.keep(place).map_err(Trouble::from))
        .inspect_err(|_| store.discard())
}

fn enough(free: u64, needed: u64) -> Result<(), Trouble> {
    if free < needed {
        Err(Trouble::NoRoom)
    } else {
        Ok(())
    }
}

fn text(web: &dyn Web, url: &str, stop: &Stop) -> Result<Vec<u8>, Trouble> {
    let mut content = Vec::new();
    web.get(url, LONGEST_TEXT, stop, &mut content)
        .map(|()| content)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::{FakeGithub, Release, Signer, release};
    use tempfile::TempDir;

    struct Setup {
        folder: TempDir,
        signer: Signer,
        github: FakeGithub,
    }

    impl Setup {
        fn new(names: &[&str]) -> Self {
            let signer = Signer::new();
            let mut github = FakeGithub::default();
            for name in names {
                github.publish(&release(name, &signer));
            }
            Self {
                folder: tempfile::tempdir().expect("a folder"),
                signer,
                github,
            }
        }

        fn store(&self) -> Store {
            Store::open(self.folder.path().join("updates"), self.signer.public()).expect("a store")
        }

        fn fetch(&self, store: &Store) -> Result<(), Trouble> {
            let listed = list(&self.github, &Stop::default()).expect("a list");
            fetch(
                &self.github,
                &listed[0],
                store,
                Place::Ready,
                &Stop::default(),
            )
        }
    }

    fn names(listed: &[Listed]) -> Vec<String> {
        listed.iter().map(|one| one.version.to_string()).collect()
    }

    #[test]
    fn the_newest_version_comes_first_whatever_its_date() {
        let setup = Setup::new(&["aio-v1.9.0", "aio-v1.10.0", "aio-v1.2.0"]);
        let listed = list(&setup.github, &Stop::default()).expect("a list");
        assert_eq!(names(&listed), ["aio-v1.10.0", "aio-v1.9.0", "aio-v1.2.0"]);
    }

    #[test]
    fn releases_that_cannot_be_installed_this_way_are_left_out() {
        let mut setup = Setup::new(&["aio-v1.1.0", "v2.0.0", "aio-test"]);
        setup.github.publish(&release("aio-v1.5.0", &setup.signer));
        setup.github.change(|one| one["draft"] = true.into());
        setup.github.publish(&release("aio-v1.0.0", &setup.signer));
        setup.github.change(|one| {
            one["assets"].as_array_mut().expect("a list").pop();
        });
        let listed = list(&setup.github, &Stop::default()).expect("a list");
        assert_eq!(names(&listed), ["aio-v1.1.0"]);
    }

    #[test]
    fn says_whether_a_release_was_accepted() {
        let mut setup = Setup::new(&["aio-v1.1.0"]);
        assert!(list(&setup.github, &Stop::default()).expect("a list")[0].accepted);
        setup.github.change(|one| one["prerelease"] = true.into());
        assert!(!list(&setup.github, &Stop::default()).expect("a list")[0].accepted);
    }

    #[test]
    fn a_page_that_is_no_list_is_odd() {
        let mut github = FakeGithub::default();
        github.say(b"<html>Please log in</html>");
        assert_eq!(list(&github, &Stop::default()).err(), Some(Trouble::Odd));
    }

    #[test]
    fn a_release_is_fetched_and_kept() {
        let setup = Setup::new(&["aio-v1.3.0"]);
        let store = setup.store();
        assert_eq!(setup.fetch(&store), Ok(()));
        let manifest = store.kept(Place::Ready).expect("kept");
        assert_eq!(manifest.version.to_string(), "aio-v1.3.0");
    }

    fn refused(change: fn(&mut Release)) -> Trouble {
        let mut setup = Setup::new(&[]);
        let mut one = release("aio-v1.3.0", &setup.signer);
        change(&mut one);
        setup.github.publish_as("aio-v1.3.0", &one);
        let store = setup.store();
        let trouble = setup.fetch(&store).expect_err("refused");
        assert_eq!(store.kept(Place::Ready), None);
        trouble
    }

    #[test]
    fn what_is_not_ours_is_refused() {
        assert_eq!(refused(|one| one.signature[3] ^= 1), Trouble::NotOurs);
        assert_eq!(refused(|one| one.json[20] ^= 1), Trouble::NotOurs);
        assert_eq!(refused(|one| one.zip[40] ^= 1), Trouble::NotOurs);
        assert_eq!(refused(|one| one.zip.truncate(50)), Trouble::NotOurs);
        assert_eq!(refused(|one| one.zip.push(0)), Trouble::Odd);
    }

    #[test]
    fn a_release_under_another_name_is_refused() {
        let mut setup = Setup::new(&[]);
        setup
            .github
            .publish_as("aio-v1.9.0", &release("aio-v1.3.0", &setup.signer));
        assert_eq!(setup.fetch(&setup.store()), Err(Trouble::NotOurs));
    }

    #[test]
    fn without_room_the_zip_is_not_fetched() {
        assert_eq!(enough(99, 100), Err(Trouble::NoRoom));
        assert_eq!(enough(100, 100), Ok(()));
    }

    #[test]
    fn a_network_that_goes_away_leaves_nothing() {
        for step in 0..4 {
            let mut setup = Setup::new(&["aio-v1.3.0"]);
            setup.github.fail_at(step, Trouble::NoNetwork);
            let store = setup.store();
            let result = list(&setup.github, &Stop::default()).and_then(|listed| {
                fetch(
                    &setup.github,
                    &listed[0],
                    &store,
                    Place::Ready,
                    &Stop::default(),
                )
            });
            assert_eq!(result, Err(Trouble::NoNetwork), "{step}");
            assert_eq!(store.kept(Place::Ready), None);
            assert!(
                !setup.folder.path().join("updates/incoming").exists(),
                "{step}"
            );
        }
    }

    #[test]
    fn storage_that_does_not_work_is_told_apart() {
        let setup = Setup::new(&["aio-v1.3.0"]);
        let store = setup.store();
        let base = setup.folder.path().join("updates");
        std::fs::remove_dir_all(&base).expect("removed");
        assert_eq!(setup.fetch(&store), Err(Trouble::NoRoom));
        std::fs::write(&base, b"a file where the folder should be").expect("written");
        assert_eq!(setup.fetch(&store), Err(Trouble::Storage));
        assert_eq!(
            Trouble::from(crate::package::Problem::Storage),
            Trouble::Storage
        );
    }
}
