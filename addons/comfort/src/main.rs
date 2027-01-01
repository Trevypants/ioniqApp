use std::io;
use std::process::ExitCode;

use comfort::program::Layout;

fn main() -> io::Result<ExitCode> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    comfort::cli::run(&args, &Layout::car())
}
