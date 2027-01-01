//! The program as it is started in the car.

use std::process::{Command, Output};

fn run(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_comfort"))
        .args(args)
        .output()
        .expect("it ran")
}

#[test]
fn says_its_version_and_how_to_use_it() {
    assert_eq!(run(&["--version"]).stdout, b"comfort 0.1.0\n");
    let wrong = run(&["fly"]);
    assert_eq!(wrong.status.code(), Some(2));
    assert_eq!(wrong.stderr, b"usage: comfort serve | --version\n");
}
