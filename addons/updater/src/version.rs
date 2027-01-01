//! The version of a release: `aio-v1.2.3`.

use std::fmt;

/// Ordered by its numbers.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Version {
    major: u32,
    minor: u32,
    patch: u32,
}

impl Version {
    /// Reads exactly what the release workflow writes.
    #[must_use]
    pub fn parse(text: &str) -> Option<Self> {
        let numbers: Vec<u32> = text
            .strip_prefix("aio-v")?
            .split('.')
            .map(|part| part.parse().ok())
            .collect::<Option<_>>()?;
        let [major, minor, patch] = numbers[..] else {
            return None;
        };
        let version = Self {
            major,
            minor,
            patch,
        };
        // Leaves out other ways to write the same numbers, such as 01 and +1
        (version.to_string() == text).then_some(version)
    }

    /// As the driver sees it: `1.2.3`.
    #[must_use]
    pub fn short(&self) -> String {
        format!("{}.{}.{}", self.major, self.minor, self.patch)
    }
}

impl fmt::Display for Version {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "aio-v{}", self.short())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn version(text: &str) -> Version {
        Version::parse(text).expect("a version")
    }

    #[test]
    fn orders_by_number_and_not_by_letter() {
        assert!(version("aio-v1.10.0") > version("aio-v1.9.9"));
        assert!(version("aio-v2.0.0") > version("aio-v1.99.99"));
        assert!(version("aio-v1.0.1") > version("aio-v1.0.0"));
        assert_eq!(version("aio-v1.0.0"), version("aio-v1.0.0"));
    }

    #[test]
    fn is_written_as_it_was_read() {
        assert_eq!(version("aio-v1.20.3").to_string(), "aio-v1.20.3");
    }

    #[test]
    fn shows_the_driver_the_numbers_only() {
        assert_eq!(version("aio-v1.20.3").short(), "1.20.3");
    }

    #[test]
    fn refuses_everything_else() {
        for text in [
            "",
            "aio-test",
            "v1.0.0",
            "aio-v1.0",
            "aio-v1.0.0.0",
            "aio-v01.0.0",
            "aio-v1.0.0-beta1",
            "aio-v1.+2.0",
            "aio-v1..0",
            "aio-v1.0.99999999999",
            " aio-v1.0.0",
            "aio-v1.0.0\n",
        ] {
            assert_eq!(Version::parse(text), None, "{text:?}");
        }
    }
}
