//! Finds, fetches and checks new versions of the car's add-on software, and installs them after a tap.

pub mod cli;
pub mod manifest;
pub mod package;
#[cfg(test)]
mod testing;
pub mod version;
