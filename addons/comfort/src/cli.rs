//! The commands of the program.

use std::io;
use std::process::ExitCode;

use crate::program::{Layout, serve};

/// Runs the command in `args`, without the program's own name.
///
/// # Errors
///
/// When `serve` cannot start.
pub fn run(args: &[String], layout: &Layout) -> io::Result<ExitCode> {
    let words: Vec<&str> = args.iter().map(String::as_str).collect();
    match words[..] {
        ["serve"] => serve(layout).map(|()| ExitCode::SUCCESS),
        ["--version"] => {
            println!("comfort {}", env!("CARGO_PKG_VERSION"));
            Ok(ExitCode::SUCCESS)
        }
        _ => {
            eprintln!("usage: comfort serve | --version");
            Ok(ExitCode::from(2))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn serves() {
        let place = tempfile::tempdir().expect("a folder");
        let mut layout = Layout::car();
        layout.folder = place.path().join("shared");
        layout.sender = place.path().join("run/TestCrypto");
        layout.end = Some(Duration::ZERO);
        assert!(run(&["serve".into()], &layout).is_ok());
        assert!(layout.folder.exists());
        for other in ["--version", "fly"] {
            assert!(run(&[other.into()], &layout).is_ok());
        }
    }
}
