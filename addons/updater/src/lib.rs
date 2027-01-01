//! Finds, fetches and checks new versions of the car's add-on software, and installs them after a tap.

pub mod app;
pub mod car;
pub mod cli;
pub mod github;
pub mod install;
pub mod local;
pub mod look;
pub mod manifest;
pub mod package;
pub mod program;
pub mod real_car;
pub mod server;
pub mod store;
#[cfg(test)]
mod testing;
pub mod text;
pub mod version;
pub mod web;
