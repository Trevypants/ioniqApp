//! The commands of the program.

use std::io::{self, Write};
use std::process::ExitCode;

/// Runs the command in `args`, without the program's own name.
///
/// # Errors
///
/// When the output cannot be written.
pub fn run(args: &[String], out: &mut dyn Write) -> io::Result<ExitCode> {
    let (text, code) = match args {
        [only] if only == "--version" => (
            concat!("updater ", env!("CARGO_PKG_VERSION")),
            ExitCode::SUCCESS,
        ),
        _ => (
            "usage: updater serve | install | --version",
            ExitCode::from(2),
        ),
    };
    writeln!(out, "{text}").map(|()| code)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_output_that_is_full_is_an_error() {
        for args in [vec!["--version".to_owned()], vec![]] {
            let mut nowhere: &mut [u8] = &mut [];
            assert!(run(&args, &mut nowhere).is_err(), "{args:?}");
        }
    }
}
