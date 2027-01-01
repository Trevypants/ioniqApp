use std::io;
use std::process::ExitCode;

use updater::program::Layout;

fn main() -> io::Result<ExitCode> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    updater::cli::run(&args, &Layout::car(), &mut io::stdout())
}
