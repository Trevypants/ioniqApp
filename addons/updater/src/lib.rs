//! Finds, fetches and checks new versions of the car's add-on software, and installs them after a tap.

pub mod cli;
pub mod github;
pub mod manifest;
pub mod package;
pub mod store;
#[cfg(test)]
mod testing;
pub mod version;
pub mod web;
