//! Every sentence that the driver gets to see.

use crate::install::{Ended, How, Refused};
use crate::version::Version;
use crate::web::Trouble;

pub const PARK_FIRST: &str = "Put the car in P to install.";
pub const PARKED_UNKNOWN: &str = "This car does not say yet when it is in P, so installing is off.";

#[must_use]
pub fn ready(version: Version) -> String {
    format!(
        "Version {} is ready. Open Updates to install it.",
        version.short()
    )
}

#[must_use]
pub fn found(version: Option<Version>) -> String {
    version.map_or("You have the newest version.".to_owned(), |version| {
        format!("Version {} is ready to install.", version.short())
    })
}

#[must_use]
pub const fn trouble(trouble: Trouble) -> &'static str {
    match trouble {
        Trouble::NoNetwork => "The internet connection did not work. Try again later.",
        Trouble::NoneSaved => {
            "No Wi-Fi network is saved. Connect once in IONIQ Control, under Wi-Fi Networks."
        }
        Trouble::NoneInRange => "None of your saved Wi-Fi networks could be reached.",
        Trouble::Clock => {
            "The car's clock may be wrong, so GitHub cannot be trusted. Set the time and try again."
        }
        Trouble::TooMany => "GitHub asks to wait. Try again in an hour.",
        Trouble::Odd => {
            "GitHub could not be reached. This Wi-Fi network may want you to log in first."
        }
        Trouble::Stopped => "Stopped.",
        Trouble::NotOurs => "The download was not signed by your own release, so it was deleted.",
        Trouble::NoRoom => "There is not enough free space in the car.",
        Trouble::Storage => "The car's storage did not work. Nothing was changed.",
    }
}

#[must_use]
pub const fn refused(refused: Refused) -> &'static str {
    match refused {
        Refused::NotParked => "Put the car in P first. Nothing was changed.",
        Refused::Nothing => "There is nothing to install.",
        Refused::Running => "Another installation is running.",
        Refused::NoRoom => trouble(Trouble::NoRoom),
        Refused::Damaged => "The download is damaged. Nothing was changed. Look for updates again.",
        Refused::Storage => trouble(Trouble::Storage),
    }
}

#[must_use]
pub fn ended(ended: Ended) -> String {
    let version = ended.version.short();
    match ended.how {
        How::Complete => format!("Version {version} is installed."),
        How::WithoutAddioCable => {
            format!(
                "Version {version} is only partly installed: addioCable is still the older one. Install it again."
            )
        }
        How::NotInstalled => {
            format!("Version {version} was not installed. You can install it again.")
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn version() -> Version {
        Version::parse("aio-v1.3.0").expect("a version")
    }

    #[test]
    fn tells_what_was_found() {
        assert_eq!(
            ready(version()),
            "Version 1.3.0 is ready. Open Updates to install it."
        );
        assert_eq!(found(Some(version())), "Version 1.3.0 is ready to install.");
        assert_eq!(found(None), "You have the newest version.");
    }

    #[test]
    fn every_trouble_has_its_own_sentence() {
        let all = [
            Trouble::NoNetwork,
            Trouble::NoneSaved,
            Trouble::NoneInRange,
            Trouble::Clock,
            Trouble::TooMany,
            Trouble::Odd,
            Trouble::Stopped,
            Trouble::NotOurs,
            Trouble::NoRoom,
            Trouble::Storage,
        ]
        .map(trouble);
        for (number, text) in all.iter().enumerate() {
            assert!(!all[..number].contains(text), "{text}");
        }
    }

    #[test]
    fn every_refusal_has_its_own_sentence() {
        let all = [
            Refused::NotParked,
            Refused::Nothing,
            Refused::Running,
            Refused::NoRoom,
            Refused::Damaged,
            Refused::Storage,
        ]
        .map(refused);
        for (number, text) in all.iter().enumerate() {
            assert!(!all[..number].contains(text), "{text}");
        }
    }

    #[test]
    fn tells_how_an_installation_ended() {
        for (how, text) in [
            (How::Complete, "Version 1.3.0 is installed."),
            (
                How::NotInstalled,
                "Version 1.3.0 was not installed. You can install it again.",
            ),
            (
                How::WithoutAddioCable,
                "Version 1.3.0 is only partly installed: addioCable is still the older one. Install it again.",
            ),
        ] {
            assert_eq!(
                ended(Ended {
                    version: version(),
                    how
                }),
                text
            );
        }
    }
}
