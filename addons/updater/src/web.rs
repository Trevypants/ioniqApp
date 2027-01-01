//! Fetching over HTTPS, so that it can be stopped at any moment.

use std::io::{Read, Write};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{RecvTimeoutError, SyncSender, sync_channel};
use std::thread;
use std::time::{Duration, Instant};

use rustls::CertificateError as Certificate;
use ureq::tls::{RootCerts, TlsConfig};
use ureq::{Agent, Body, Error, http::Response};

use crate::package::Problem;

const BLOCK: usize = 64 * 1024;
const MOST_REDIRECTS: usize = 5;

/// Why looking for an update, or fetching it, did not work.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Trouble {
    /// No network, or it broke off.
    NoNetwork,
    /// IONIQ Tools knows no network to connect to.
    NoneSaved,
    /// None of the saved networks is here.
    NoneInRange,
    /// Certificates look too old or too new, so the car's clock is probably wrong.
    Clock,
    /// GitHub wants us to wait.
    TooMany,
    /// An answer, but not one that GitHub would give. A network may ask for a login first.
    Odd,
    /// Stopped from outside.
    Stopped,
    /// Not signed by our release job, or not what was signed.
    NotOurs,
    NoRoom,
    /// The car's storage does not work.
    Storage,
}

impl From<Problem> for Trouble {
    fn from(problem: Problem) -> Self {
        match problem {
            Problem::Damaged => Self::NotOurs,
            Problem::Storage => Self::Storage,
        }
    }
}

/// Ends work in another thread.
#[derive(Clone, Debug, Default)]
pub struct Stop(Arc<AtomicBool>);

impl Stop {
    pub fn set(&self) {
        self.0.store(true, Ordering::Relaxed);
    }

    #[must_use]
    pub fn is_set(&self) -> bool {
        self.0.load(Ordering::Relaxed)
    }
}

/// Something that can fetch.
pub trait Web {
    /// Writes what is at `url` to `to`, at most `limit` bytes.
    ///
    /// # Errors
    ///
    /// When it is not there completely.
    fn get(&self, url: &str, limit: u64, stop: &Stop, to: &mut dyn Write) -> Result<(), Trouble>;
}

/// The real one. It asks GitHub only.
pub struct Internet {
    agent: Agent,
    allowed: fn(&str) -> bool,
    /// How long nothing may arrive.
    patience: Duration,
}

impl Default for Internet {
    fn default() -> Self {
        Self {
            agent: Agent::config_builder()
                .tls_config(tls(RootCerts::WebPki))
                .user_agent("ioniq-updater")
                .http_status_as_error(false)
                .max_redirects(0)
                .max_redirects_will_error(false)
                // Only ends a thread that nobody waits for any more
                .timeout_global(Some(Duration::from_mins(15)))
                .build()
                .new_agent(),
            allowed: is_github,
            patience: Duration::from_secs(20),
        }
    }
}

/// With the one cryptography library that builds for the car without more C.
fn tls(trusted: RootCerts) -> TlsConfig {
    #[expect(
        deprecated,
        reason = "it lacks post-quantum algorithms, and the signature protects what we fetch"
    )]
    let provider = rustls::crypto::ring::default_provider();
    TlsConfig::builder()
        .unversioned_rustls_crypto_provider(Arc::new(provider))
        .root_certs(trusted)
        .build()
}

impl Web for Internet {
    fn get(&self, url: &str, limit: u64, stop: &Stop, to: &mut dyn Write) -> Result<(), Trouble> {
        let (send, receive) = sync_channel(4);
        let (agent, allowed, url) = (self.agent.clone(), self.allowed, url.to_owned());
        // Reading blocks. In a thread of its own it can be left behind when it takes too long.
        thread::spawn(move || {
            let end = find(&agent, allowed, url).and_then(|found| read(found, &send));
            // Nobody listens any more after a stop
            send.send(end.map(|()| None)).unwrap_or_default();
        });
        let mut left = limit;
        let mut last = Instant::now();
        while !stop.is_set() {
            match receive.recv_timeout(Duration::from_millis(100)) {
                Ok(Ok(Some(block))) => {
                    let block: Vec<u8> = block;
                    left = left.checked_sub(block.len() as u64).ok_or(Trouble::Odd)?;
                    to.write_all(&block).or(Err(Trouble::Storage))?;
                    last = Instant::now();
                }
                Ok(end) => return end.map(|_| ()),
                Err(RecvTimeoutError::Timeout) if last.elapsed() < self.patience => {}
                Err(_) => return Err(Trouble::NoNetwork),
            }
        }
        Err(Trouble::Stopped)
    }
}

/// Our releases are on these addresses, and nothing else is asked.
fn is_github(url: &str) -> bool {
    let host = url
        .strip_prefix("https://")
        .and_then(|rest| rest.split('/').next());
    host.is_some_and(|host| {
        let plain = host
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b".-".contains(&byte));
        plain
            && (["github.com", "api.github.com"].contains(&host)
                || host.ends_with(".githubusercontent.com"))
    })
}

/// Follows redirects by hand, so that each address is checked.
fn find(
    agent: &Agent,
    allowed: fn(&str) -> bool,
    mut url: String,
) -> Result<Response<Body>, Trouble> {
    for _ in 0..MOST_REDIRECTS {
        if !allowed(&url) {
            break;
        }
        let answer = agent.get(&url).call().map_err(|error| trouble(&error))?;
        match answer.status().as_u16() {
            200 => return Ok(answer),
            301..=308 => {
                let next = answer
                    .headers()
                    .get("location")
                    .and_then(|next| next.to_str().ok());
                next.unwrap_or_default().clone_into(&mut url);
            }
            403 | 429 => return Err(Trouble::TooMany),
            _ => break,
        }
    }
    Err(Trouble::Odd)
}

fn read(
    found: Response<Body>,
    send: &SyncSender<Result<Option<Vec<u8>>, Trouble>>,
) -> Result<(), Trouble> {
    let mut body = found.into_body().into_reader();
    loop {
        let mut block = vec![0; BLOCK];
        let length = body.read(&mut block).or(Err(Trouble::NoNetwork))?;
        block.truncate(length);
        if length == 0 || send.send(Ok(Some(block))).is_err() {
            return Ok(());
        }
    }
}

fn trouble(error: &Error) -> Trouble {
    let inner = if let Error::Io(error) = error {
        error.get_ref().and_then(|inner| inner.downcast_ref())
    } else {
        None
    };
    let network = matches!(
        error,
        Error::Io(_) | Error::HostNotFound | Error::Timeout(_) | Error::ConnectionFailed
    );
    match inner {
        Some(rustls::Error::InvalidCertificate(
            Certificate::Expired
            | Certificate::ExpiredContext { .. }
            | Certificate::NotValidYet
            | Certificate::NotValidYetContext { .. },
        )) => Trouble::Clock,
        None if network => Trouble::NoNetwork,
        _ => Trouble::Odd,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::{Served, Site, Tls, closed_port};
    use std::time::Instant;

    fn get(web: &Internet, url: &str, limit: u64) -> Result<Vec<u8>, Trouble> {
        let mut content = Vec::new();
        web.get(url, limit, &Stop::default(), &mut content)
            .map(|()| content)
    }

    impl Internet {
        /// Asks any address, and trusts only this certificate if there is one.
        fn for_tests(authority: &[u8]) -> Self {
            let trusted = if authority.is_empty() {
                RootCerts::WebPki
            } else {
                let certificate = ureq::tls::Certificate::from_der(authority).to_owned();
                RootCerts::Specific(Arc::new(vec![certificate]))
            };
            let real = Self::default();
            let config = real.agent.config().clone();
            let agent = Agent::config_builder()
                .tls_config(tls(trusted))
                .user_agent(config.user_agent().clone())
                .http_status_as_error(config.http_status_as_error())
                .max_redirects(config.max_redirects())
                .max_redirects_will_error(config.max_redirects_will_error())
                .build()
                .new_agent();
            Self {
                agent,
                allowed: |_| true,
                ..real
            }
        }
    }

    fn plain() -> Internet {
        Internet::for_tests(&[])
    }

    #[test]
    fn fetches_what_is_there() {
        let site = Site::plain(|_| Served::ok(b"content"));
        assert_eq!(
            get(&plain(), &site.url("/a"), 7).as_deref(),
            Ok(&b"content"[..])
        );
        assert_eq!(site.requests()[0].path, "/a");
    }

    #[test]
    fn says_nothing_about_the_car() {
        let site = Site::plain(|_| Served::ok(b""));
        assert_eq!(get(&plain(), &site.url("/"), 1), Ok(Vec::new()));
        let mut headers = site.requests()[0].headers.clone();
        headers.sort();
        let names: Vec<&str> = headers
            .iter()
            .map(|line| line.split(':').next().unwrap_or(""))
            .collect();
        assert_eq!(names, ["accept", "host", "user-agent"]);
        assert!(headers.contains(&"user-agent: ioniq-updater".to_owned()));
    }

    #[test]
    fn follows_to_another_address_a_few_times() {
        let site = Site::plain(|path| match path {
            "/start" => Served::to("/end"),
            "/end" => Served::ok(b"here"),
            _ => Served::to("/round"),
        });
        assert_eq!(
            get(&plain(), &site.url("/start"), 9).as_deref(),
            Ok(&b"here"[..])
        );
        assert_eq!(get(&plain(), &site.url("/round"), 9), Err(Trouble::Odd));
        assert!(site.requests().len() < 12);
    }

    #[test]
    fn a_way_to_nowhere_is_odd() {
        let site = Site::plain(|_| Served::status(302, b""));
        assert_eq!(get(&plain(), &site.url("/"), 9), Err(Trouble::Odd));
    }

    #[test]
    fn only_github_is_asked() {
        for url in [
            "https://api.github.com/repos/a/b/releases",
            "https://github.com/a/b/releases/download/c/d.zip",
            "https://release-assets.githubusercontent.com/x?y=z",
            "https://objects.githubusercontent.com/x",
        ] {
            assert!(is_github(url), "{url}");
        }
        for url in [
            "http://github.com/a",
            "https://github.com.example.org/a",
            "https://examplegithubusercontent.com/a",
            "https://user@example.org/github.com",
            "https://github.com@example.org/",
            "ftp://github.com/",
            "",
        ] {
            assert!(!is_github(url), "{url}");
        }
        assert_eq!(
            get(&Internet::default(), "https://example.org/", 9),
            Err(Trouble::Odd)
        );
    }

    #[test]
    fn more_than_was_announced_is_odd() {
        let site = Site::plain(|_| Served::ok(b"12345678"));
        assert_eq!(get(&plain(), &site.url("/"), 7), Err(Trouble::Odd));
    }

    #[test]
    fn answers_that_are_no_answer() {
        for (status, trouble) in [
            (404, Trouble::Odd),
            (500, Trouble::Odd),
            (403, Trouble::TooMany),
            (429, Trouble::TooMany),
        ] {
            let site = Site::plain(move |_| Served::status(status, b""));
            assert_eq!(get(&plain(), &site.url("/"), 9), Err(trouble), "{status}");
        }
    }

    #[test]
    fn without_a_network_it_says_so() {
        assert_eq!(get(&plain(), &closed_port(), 9), Err(Trouble::NoNetwork));
        assert_eq!(
            get(&plain(), "http://no-such-name.invalid/", 9),
            Err(Trouble::NoNetwork)
        );
    }

    #[test]
    fn a_download_that_ends_early_is_a_broken_network() {
        let site = Site::plain(|_| Served::ok(b"1234").announcing(100));
        assert_eq!(get(&plain(), &site.url("/"), 100), Err(Trouble::NoNetwork));
    }

    #[test]
    fn a_download_that_stands_still_is_given_up() {
        let site = Site::plain(|_| Served::ok(b"1234").announcing(100).then_waiting());
        let mut web = plain();
        web.patience = Duration::from_millis(300);
        assert_eq!(get(&web, &site.url("/"), 100), Err(Trouble::NoNetwork));
    }

    #[test]
    fn it_can_be_stopped_while_it_waits() {
        let site = Site::plain(|_| Served::ok(b"1234").announcing(100).then_waiting());
        let stop = Stop::default();
        let from_outside = stop.clone();
        let begin = Instant::now();
        let waiting = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(200));
            from_outside.set();
        });
        let result = plain().get(&site.url("/"), 100, &stop, &mut Vec::new());
        assert_eq!(result, Err(Trouble::Stopped));
        assert!(begin.elapsed() < Duration::from_secs(1));
        waiting.join().expect("ended");
    }

    #[test]
    fn storage_that_is_full_is_not_the_networks_fault() {
        let site = Site::plain(|_| Served::ok(b"12345678"));
        let mut small: &mut [u8] = &mut [0; 3];
        let result = plain().get(&site.url("/"), 9, &Stop::default(), &mut small);
        assert_eq!(result, Err(Trouble::Storage));
    }

    #[test]
    fn a_site_with_a_good_certificate_is_trusted() {
        let site = Site::secure(Tls::Good, |_| Served::ok(b"safe"));
        let web = Internet::for_tests(&site.authority());
        assert_eq!(get(&web, &site.url("/"), 9).as_deref(), Ok(&b"safe"[..]));
    }

    #[test]
    fn a_certificate_of_another_time_points_to_the_clock() {
        for time in [Tls::Expired, Tls::NotYetValid] {
            let site = Site::secure(time, |_| Served::ok(b""));
            let web = Internet::for_tests(&site.authority());
            assert_eq!(
                get(&web, &site.url("/"), 9),
                Err(Trouble::Clock),
                "{time:?}"
            );
        }
    }

    #[test]
    fn a_stranger_in_between_is_odd() {
        let site = Site::secure(Tls::Good, |_| Served::ok(b"log in here"));
        let web = Internet::for_tests(&[]);
        assert_eq!(get(&web, &site.url("/"), 9), Err(Trouble::Odd));
    }
}
