//! The folder that the card and this program share. The card cannot do more than write a picture with a name of its
//! choice and read a file.

use std::ffi::CString;
use std::fs;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use crate::comfort::Tap;

/// An older tap is not what the driver wants now.
const FRESH: Duration = Duration::from_secs(3);

/// The car's system (Smack) also looks at a label, next to the owner and the rights. This one means "for everybody", as
/// on the files of the card itself. Elsewhere there are no such labels, and this does nothing.
fn share(path: &Path) {
    let path = CString::new(path.as_os_str().as_bytes()).unwrap_or_default();
    // SAFETY: both texts end with a zero, and the value is one byte long
    unsafe {
        libc::setxattr(
            path.as_ptr(),
            c"security.SMACK64".as_ptr(),
            c"*".as_ptr().cast(),
            1,
            0,
        );
    }
}

#[derive(Debug)]
pub struct Folder(PathBuf);

impl Folder {
    /// Makes it, and throws away what was tapped before.
    ///
    /// # Errors
    ///
    /// When it cannot be made.
    pub fn open(path: &Path) -> io::Result<Self> {
        let folder = Self(path.to_owned());
        fs::create_dir_all(path)
            // The card runs as another user
            .and_then(|()| fs::set_permissions(path, fs::Permissions::from_mode(0o777)))
            .map(|()| {
                share(path);
                drop(folder.taps());
                folder
            })
    }

    /// The taps since the last time, the first one first.
    #[must_use]
    pub fn taps(&self) -> Vec<Tap> {
        let now = SystemTime::now();
        let mut taps: Vec<(u64, Tap)> = fs::read_dir(&self.0)
            .into_iter()
            .flatten()
            .flatten()
            .filter_map(|entry| {
                let name = entry.file_name();
                let (number, tap) = name.to_str()?.strip_suffix(".png")?.split_once('-')?;
                let made = entry.metadata().and_then(|about| about.modified()).ok();
                fs::remove_file(entry.path()).ok()?;
                made.filter(|made| *made + FRESH > now)?;
                number.parse().ok().zip(Tap::parse(tap))
            })
            .collect();
        taps.sort_by_key(|(number, _)| *number);
        taps.into_iter().map(|(_, tap)| tap).collect()
    }

    /// Writes what the card shows. It never sees half a line.
    ///
    /// # Errors
    ///
    /// When it cannot be written.
    pub fn show(&self, line: &str) -> io::Result<()> {
        let new = self.0.join("line.new");
        fs::write(&new, line).and_then(|()| {
            share(&new);
            fs::rename(&new, self.0.join("line"))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::OsStr;

    const WARMER: Tap = Tap::Seat {
        passenger: false,
        warmer: true,
    };

    fn tap(path: &Path, name: &str, age: u64) {
        let file = fs::File::create(path.join(name)).expect("made");
        let made = SystemTime::now() - Duration::from_secs(age);
        file.set_modified(made).expect("its time");
    }

    #[test]
    fn gives_each_fresh_tap_once_and_in_order() {
        let place = tempfile::tempdir().expect("a folder");
        let folder = Folder::open(place.path()).expect("opened");
        tap(place.path(), "2-driver-warmer.png", 0);
        tap(place.path(), "1-wheel.png", 0);
        tap(place.path(), "3-passenger-cooler.png", 9);
        tap(place.path(), "4-window.png", 0);
        tap(place.path(), "x-wheel.png", 0);
        tap(place.path(), "line", 0);
        assert_eq!(folder.taps(), [Tap::Wheel, WARMER]);
        assert_eq!(folder.taps(), []);
        let left: Vec<_> = fs::read_dir(place.path())
            .expect("read")
            .flatten()
            .collect();
        assert_eq!(left.len(), 1);
    }

    #[test]
    fn leaves_alone_what_is_not_a_tap() {
        let place = tempfile::tempdir().expect("a folder");
        let folder = Folder::open(place.path()).expect("opened");
        tap(place.path(), "wheel.png", 0);
        fs::write(place.path().join(OsStr::from_bytes(b"1-\xff.png")), "").expect("made");
        fs::create_dir(place.path().join("1-wheel.png")).expect("made");
        assert_eq!(folder.taps(), []);
        assert_eq!(fs::read_dir(place.path()).expect("read").count(), 3);
    }

    #[test]
    fn what_was_tapped_before_the_start_does_not_count() {
        let place = tempfile::tempdir().expect("a folder");
        tap(place.path(), "1-wheel.png", 0);
        let folder = Folder::open(place.path()).expect("opened");
        assert_eq!(folder.taps(), []);
    }

    #[test]
    fn shows_a_line_to_everybody() {
        let place = tempfile::tempdir().expect("a folder");
        let path = place.path().join("new");
        let folder = Folder::open(&path).expect("opened");
        folder.show("n=1 wheel=0").expect("shown");
        assert_eq!(
            fs::read_to_string(path.join("line")).expect("read"),
            "n=1 wheel=0"
        );
        let mode = fs::metadata(&path).expect("there").permissions().mode();
        assert_eq!(mode & 0o777, 0o777);
        fs::remove_dir_all(&path).expect("removed");
        assert!(folder.show("").is_err());
        assert_eq!(folder.taps(), []);
    }
}
