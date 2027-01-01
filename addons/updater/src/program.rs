//! Puts the parts together for the car they run in.

use std::io;
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use rustix::process::setsid;

use crate::app::App;
use crate::install::Installer;
use crate::real_car::{Places, RealCar};
use crate::server;
use crate::store::Store;
use crate::web::Internet;

/// The public half of the key that signs our releases, as 64 hexadecimal digits. Only a test of the whole way builds with
/// another one.
const KEY: &str = match option_env!("UPDATER_TEST_KEY") {
    Some(key) => key,
    None => include_str!("../keys/release.pub"),
};

/// Where the program runs, and how long.
#[derive(Clone, Debug)]
pub struct Layout {
    /// The folder that everything is below.
    pub root: PathBuf,
    /// Where the page finds us.
    pub port: u16,
    /// Time between two looks at the car.
    pub every: Duration,
    /// How many of those before the program ends.
    pub times: usize,
}

impl Layout {
    #[must_use]
    pub fn car() -> Self {
        Self {
            root: "/".into(),
            port: 8791,
            every: Duration::from_secs(5),
            times: usize::MAX,
        }
    }

    fn installer(&self) -> Installer {
        let own = self.own();
        Installer {
            processes: self.root.join("proc"),
            run: self.root.join("run"),
            program: own.join("updater"),
            start: own.join("run.sh"),
            patience: Duration::from_mins(2),
        }
    }

    fn ioniq_tools(&self) -> PathBuf {
        self.root.join("rw_data/ioniqapp")
    }

    fn own(&self) -> PathBuf {
        self.ioniq_tools().join("addons/updater")
    }

    fn car_itself(&self) -> RealCar {
        RealCar::new(Places {
            port: 8787,
            programs: "/usr/sbin:/usr/bin:/sbin:/bin".into(),
            session: self.root.join("tmp"),
            ioniq_tools: self.ioniq_tools(),
            addiocable: self.root.join("rw_data/om/iap2"),
            own: self.own(),
            run: self.root.join("run"),
        })
    }
}

/// Answers the page and does what happens by itself.
///
/// # Errors
///
/// When it runs already, or the car's storage does not work.
pub fn serve(layout: &Layout) -> io::Result<()> {
    // First, because only one can have the port. A second one must not touch the files of the first
    let listener = TcpListener::bind(("127.0.0.1", layout.port))?;
    let store = Store::open(layout.ioniq_tools().join("updates"), key(KEY));
    let store = store.or(Err(io::Error::other("the storage does not work")))?;
    let app = Arc::new(App::new(
        Arc::new(layout.car_itself()),
        Box::new(Internet::default()),
        store,
        layout.installer(),
        now,
    ));
    let answers = Arc::clone(&app);
    thread::spawn(move || server::serve(&answers, &listener));
    for _ in 0..layout.times {
        thread::sleep(layout.every);
        app.tick();
    }
    Ok(())
}

/// Runs the installer in `work`, and outlives the program that started this one.
pub fn install(layout: &Layout, work: &Path) {
    // It only fails for a process that leads a group already, which is as good
    setsid().ok();
    layout.installer().install(work);
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

/// A digit that is none counts as 0, and then no signature fits.
fn key(text: &str) -> [u8; 32] {
    let mut digits = text.chars().map(|digit| {
        digit
            .to_digit(16)
            .and_then(|digit| u8::try_from(digit).ok())
            .unwrap_or(0)
    });
    std::array::from_fn(|_| digits.next().unwrap_or(0) * 16 + digits.next().unwrap_or(0))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn layout(root: &Path) -> Layout {
        Layout {
            root: root.into(),
            port: 0,
            every: Duration::from_millis(1),
            times: 2,
        }
    }

    #[test]
    fn in_the_car_it_runs_until_the_end() {
        let layout = Layout::car();
        assert_eq!((layout.port, layout.times), (8791, usize::MAX));
        assert_eq!(layout.own(), Path::new("/rw_data/ioniqapp/addons/updater"));
    }

    #[test]
    fn serves_and_makes_its_folder() {
        let folder = tempfile::tempdir().expect("a folder");
        serve(&layout(folder.path())).expect("served");
        assert!(folder.path().join("rw_data/ioniqapp/updates").is_dir());
    }

    #[test]
    fn a_second_one_ends_and_leaves_the_files_alone() {
        let folder = tempfile::tempdir().expect("a folder");
        let first = TcpListener::bind("127.0.0.1:0").expect("a port");
        let port = first.local_addr().expect("its address").port();
        let second = Layout {
            port,
            ..layout(folder.path())
        };
        assert!(serve(&second).is_err());
        assert!(!folder.path().join("rw_data").exists());
    }

    #[test]
    fn storage_that_does_not_work_ends_it() {
        let folder = tempfile::tempdir().expect("a folder");
        fs::write(folder.path().join("rw_data"), "a file").expect("written");
        assert!(serve(&layout(folder.path())).is_err());
    }

    #[test]
    fn installs_and_starts_the_add_on_again() {
        let folder = tempfile::tempdir().expect("a folder");
        let own = layout(folder.path()).own();
        fs::create_dir_all(&own).expect("made");
        fs::create_dir(folder.path().join("run")).expect("made");
        fs::write(folder.path().join("payload.sh"), "echo \"$1\"\nexit 1\n").expect("written");
        fs::write(
            own.join("run.sh"),
            format!("echo \"$1\" > '{}'\n", own.join("did").display()),
        )
        .expect("written");
        install(&layout(folder.path()), folder.path());
        let log = fs::read_to_string(folder.path().join("run/updater-install.log")).expect("a log");
        assert_eq!(log, format!("{}\n", folder.path().display()));
        assert_eq!(
            fs::read_to_string(own.join("did")).expect("started"),
            "start\n"
        );
    }

    #[test]
    fn reads_the_key() {
        let text = format!("0aff{}\n", "01".repeat(30));
        assert_eq!(key(&text)[..3], [10, 255, 1]);
        assert_eq!(key("x"), [0; 32]);
        assert_eq!(KEY.trim().len(), 64);
        assert_ne!(key(KEY), [0; 32]);
    }

    #[test]
    fn knows_the_time() {
        assert!(now() > 1_700_000_000);
    }
}
