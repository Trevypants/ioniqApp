//! The commands of the program.

use std::io::{self, Write};
use std::path::Path;
use std::process::ExitCode;

use crate::program::{Layout, install, serve};

/// Runs the command in `args`, without the program's own name.
///
/// # Errors
///
/// When the output cannot be written, or `serve` cannot start.
pub fn run(args: &[String], layout: &Layout, out: &mut dyn Write) -> io::Result<ExitCode> {
    let words: Vec<&str> = args.iter().map(String::as_str).collect();
    match words[..] {
        ["serve"] => serve(layout).map(|()| ExitCode::SUCCESS),
        ["install", folder] => {
            install(layout, Path::new(folder));
            Ok(ExitCode::SUCCESS)
        }
        ["--version"] => {
            writeln!(out, "updater {}", env!("CARGO_PKG_VERSION")).map(|()| ExitCode::SUCCESS)
        }
        _ => writeln!(out, "usage: updater serve | install <folder> | --version")
            .map(|()| ExitCode::from(2)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::time::Duration;

    fn run_in(root: &Path, args: &[&str], out: &mut dyn Write) -> io::Result<ExitCode> {
        let layout = Layout {
            root: root.into(),
            port: 0,
            every: Duration::ZERO,
            times: 1,
        };
        let args: Vec<String> = args.iter().map(|word| (*word).to_owned()).collect();
        run(&args, &layout, out)
    }

    #[test]
    fn an_output_that_is_full_is_an_error() {
        for args in [&["--version"][..], &[]] {
            let mut nowhere: &mut [u8] = &mut [];
            assert!(
                run_in(Path::new("/nowhere"), args, &mut nowhere).is_err(),
                "{args:?}"
            );
        }
    }

    #[test]
    fn serves_or_installs() {
        let folder = tempfile::tempdir().expect("a folder");
        let root = folder.path();
        assert!(run_in(root, &["serve"], &mut Vec::new()).is_ok());
        assert!(root.join("rw_data/ioniqapp/updates").exists());

        fs::create_dir(root.join("run")).expect("made");
        fs::write(root.join("payload.sh"), "exit 1\n").expect("written");
        let name = root.to_str().expect("a name");
        assert!(run_in(root, &["install", name], &mut Vec::new()).is_ok());
        assert!(root.join("run/updater-install.log").exists());
    }
}
