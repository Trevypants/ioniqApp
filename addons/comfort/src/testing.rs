//! Helpers for tests.

use std::io;
use std::process::Command;
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::thread::sleep;
use std::time::Duration;

/// The tests share one network, so only one at a time uses it.
static ONE: Mutex<()> = Mutex::new(());

/// A network like the car's, without a car. `tests/network.py` makes it and sends on it.
pub struct Network {
    alone: MutexGuard<'static, ()>,
}

fn python(words: &[String]) -> io::Result<bool> {
    let script = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/network.py");
    Command::new("python3")
        .arg(script)
        .args(words)
        .status()
        .map(|status| status.success())
}

impl Network {
    pub fn new() -> Self {
        let alone = ONE.lock().unwrap_or_else(PoisonError::into_inner);
        assert!(python(&["make".into()]).expect("python"));
        Self { alone }
    }

    pub fn send(&self, id: u32, data: [u8; 8]) {
        let data = data.map(|byte| format!("{byte:02x}")).concat();
        let sent = python(&["send".into(), format!("{id:x}"), data]).expect("python");
        assert!(sent, "{:?}", self.alone);
    }
}

pub fn wait_until(done: &dyn Fn() -> bool) {
    let mut left = 200;
    while !done() {
        left -= 1;
        assert!(left > 0, "it did not happen");
        sleep(Duration::from_millis(20));
    }
}
