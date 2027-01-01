//! Runs the finished program.

use std::process::{Command, Output};

fn updater(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_updater"))
        .args(args)
        .output()
        .expect("the program starts")
}

#[test]
fn tells_its_version() {
    let output = updater(&["--version"]);
    assert_eq!(output.stdout, b"updater 0.1.0\n");
    assert!(output.status.success());
}

#[test]
fn explains_itself_when_asked_for_something_unknown() {
    for args in [&[][..], &["fly"], &["--version", "extra"]] {
        let output = updater(args);
        assert_eq!(
            output.stdout,
            b"usage: updater serve | install <folder> | --version\n"
        );
        assert_eq!(output.status.code(), Some(2), "{args:?}");
    }
}
