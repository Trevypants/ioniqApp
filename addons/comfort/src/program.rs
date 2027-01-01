//! Runs as long as the car's screen does.

use std::fs;
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::thread::sleep;
use std::time::{Duration, Instant};

use crate::comfort::{Comfort, Press};
use crate::ear::Ear;
use crate::folder::{Folder, share};

const TICK: Duration = Duration::from_millis(100);
/// The card takes an older line for a program that has stopped.
const ALIVE: Duration = Duration::from_secs(1);
/// Seconds after the start at which the car is asked to say everything once, if it has not.
const ASK: [u64; 3] = [5, 30, 120];

/// Where things are in the car.
#[derive(Clone, Debug)]
pub struct Layout {
    pub folder: PathBuf,
    /// The program of addioCable that gives the climate commands to the car.
    pub original: PathBuf,
    /// Where our copy of it goes, and its name. The car silently ignores a program whose file name is not on its list.
    /// IONIQ Tools heats the seats at the start under this name too.
    pub sender: PathBuf,
    /// When to ask, as seconds after the start.
    pub ask: Vec<u64>,
    /// How long it runs. Without an end in the car.
    pub end: Option<Duration>,
}

impl Layout {
    #[must_use]
    pub fn car() -> Self {
        Self {
            folder: "/tmp/ioniq_comfort".into(),
            original: "/rw_data/om/iap2/iap2vs".into(),
            sender: "/run/ioniq_comfort/TestCrypto".into(),
            ask: ASK.to_vec(),
            end: None,
        }
    }

    fn copy_sender(&self) {
        let result = fs::create_dir_all(self.sender.with_file_name(""))
            .and_then(|()| fs::copy(&self.original, &self.sender))
            .and(fs::set_permissions(
                &self.sender,
                fs::Permissions::from_mode(0o755),
            ));
        share(&self.sender);
        println!("a copy of the sender: {result:?}");
    }

    /// Whether it went well.
    fn call(&self, words: &[String]) -> bool {
        let result = Command::new(&self.sender)
            .args(words)
            .stdin(Stdio::null())
            .status();
        println!("{}: {result:?}", words.join(" "));
        result.is_ok_and(|status| status.success())
    }

    fn send(&self, press: &Press) {
        let hex = |bytes: [u8; 11]| bytes.map(|byte| format!("{byte:02X}")).concat();
        let sent = self.call(&[
            "call-pair".into(),
            press.held.to_string(),
            hex(press.down),
            hex(press.up),
        ]);
        if !sent {
            // The button may have gone down all the same, and must not stay there
            let up = press.up.map(|byte| byte.to_string());
            self.call(&[&["call".to_owned()][..], &up].concat());
        }
    }
}

/// # Errors
///
/// When the car's messages cannot be heard or the folder cannot be made.
pub fn serve(layout: &Layout) -> io::Result<()> {
    Ear::open()
        .and_then(|ear| Folder::open(&layout.folder).map(|folder| (ear, folder)))
        .map(|(ear, folder)| run(layout, &ear, &folder))
}

fn run(layout: &Layout, ear: &Ear, folder: &Folder) {
    layout.copy_sender();
    let start = Instant::now();
    let mut comfort = Comfort::default();
    let mut ask = layout
        .ask
        .iter()
        .map(|after| Duration::from_secs(*after))
        .peekable();
    let (mut shown, mut when, mut number) = (None, Duration::ZERO, 0_u64);
    while layout.end.is_none_or(|end| start.elapsed() < end) {
        for (id, data) in ear.heard() {
            comfort.hear(id, data);
        }
        for tap in folder.taps() {
            comfort.tap(tap, start.elapsed());
        }
        for press in comfort.due(start.elapsed()) {
            layout.send(&press);
        }
        let now = start.elapsed();
        if ask.next_if(|after| now >= *after).is_some() && !comfort.complete() {
            layout.call(&["ask-initial".into()]);
        }
        let line = comfort.line();
        if shown.as_ref() != Some(&line) || now >= when + ALIVE {
            number += 1;
            // Without it the card shows its own tiles again
            folder
                .show(&format!("n={number}{line}\n"))
                .unwrap_or_default();
            (shown, when) = (Some(line), now);
        }
        sleep(TICK);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::comfort::{CLIMATE, DRIVER, PASSENGER, WHEEL};
    use crate::testing::{Network, wait_until};
    use std::fs;
    use std::path::Path;
    use std::thread;

    /// A stand-in for addioCable's program that writes down how it was called.
    fn layout(place: &Path, seconds: u64) -> Layout {
        let original = place.join("iap2vs");
        fs::write(&original, "#!/bin/sh\necho \"$*\" >> \"$0.calls\"\n").expect("written");
        Layout {
            folder: place.join("shared"),
            original,
            sender: place.join("run/TestCrypto"),
            ask: vec![0, 1],
            end: Some(Duration::from_secs(seconds)),
        }
    }

    #[test]
    fn a_tap_becomes_a_command_and_the_answer_is_shown() {
        let place = tempfile::tempdir().expect("a folder");
        let layout = layout(place.path(), 4);
        let calls = place.path().join("run/TestCrypto.calls");
        let read = |path: &Path| fs::read_to_string(path).unwrap_or_default();
        let line = layout.folder.join("line");
        let network = Network::new();
        let running = layout.clone();
        let program = thread::spawn(move || serve(&running));

        // The car has said nothing: it is asked
        wait_until(&|| read(&calls) == "ask-initial\n");
        network.send(CLIMATE, [0; 8]);
        network.send(DRIVER, [6 | 2 << 3; 8]);
        network.send(PASSENGER, [6 | 2 << 3; 8]);
        network.send(WHEEL, [0; 8]);
        wait_until(&|| read(&line).ends_with(" driver=0/3/3 passenger=0/3/3 wheel=0\n"));

        fs::write(layout.folder.join("1-driver-warmer.png"), "").expect("tapped");
        wait_until(&|| read(&line).contains(" driver=1/3/3 "));
        let wanted = "ask-initial\ncall-pair 120 04A208FFFFFFFF6FFFFFFF 04A208FFFFFFFFFFFFFFFF\n";
        wait_until(&|| read(&calls) == wanted);

        assert!(program.join().expect("it ended").is_ok());
        // Everything was said by then, so the car was not asked again. And it showed that it was alive
        assert_eq!(read(&calls), wanted);
        let number = read(&line)[2..].split(' ').next().map(str::parse::<u32>);
        assert!(number.expect("a number").expect("a number") > 3);
    }

    #[test]
    fn a_sender_that_is_not_there_does_not_stop_it() {
        let place = tempfile::tempdir().expect("a folder");
        let mut layout = layout(place.path(), 0);
        layout.original = place.path().join("nothing");
        assert!(!layout.call(&["ask-initial".into()]));
        assert!(serve(&layout).is_ok());
    }

    #[test]
    fn a_press_that_failed_is_let_go() {
        let place = tempfile::tempdir().expect("a folder");
        let layout = layout(place.path(), 0);
        let script = "#!/bin/sh\necho \"$*\" >> \"$0.calls\"\n[ \"$1\" = call ]\n";
        fs::write(&layout.original, script).expect("written");
        layout.copy_sender();
        layout.send(&Press {
            held: 120,
            down: [1; 11],
            up: [255; 11],
        });
        let calls = fs::read_to_string(place.path().join("run/TestCrypto.calls")).expect("calls");
        let (down, up) = ("01".repeat(11), "FF".repeat(11));
        let bytes = ["255"; 11].join(" ");
        assert_eq!(calls, format!("call-pair 120 {down} {up}\ncall {bytes}\n"));
    }

    #[test]
    fn in_the_car_the_sender_has_a_name_that_the_car_listens_to() {
        assert!(Layout::car().sender.ends_with("TestCrypto"));
    }

    #[test]
    fn a_folder_that_cannot_be_made_is_an_error() {
        let place = tempfile::tempdir().expect("a folder");
        let mut layout = layout(place.path(), 0);
        layout.folder = layout.original.join("below a file");
        assert!(serve(&layout).is_err());
    }

    #[test]
    fn in_the_car_it_does_not_end() {
        assert_eq!(Layout::car().end, None);
    }
}
