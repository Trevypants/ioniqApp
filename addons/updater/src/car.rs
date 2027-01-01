//! What the rules need from the car.

use crate::version::Version;

/// What the one Wi-Fi radio does.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Radio {
    /// It is the hotspot for wireless `CarPlay` and Android Auto, or is about to be.
    Hotspot,
    /// It is connected to a network.
    Network,
    Off,
    Unknown,
}

/// The versions in the car.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Installed {
    /// The release that this program came with.
    pub version: Option<Version>,
    pub ioniq_tools: String,
    pub addiocable: String,
}

pub trait Car: Send + Sync {
    /// Is the car switched on? None: it does not say.
    fn ignition(&self) -> Option<bool>;
    /// Is it in P and standing still? None: it does not say.
    fn parked(&self) -> Option<bool>;
    /// Is a phone connected to the hotspot?
    fn phone_connected(&self) -> bool;
    fn radio(&self) -> Radio;
    fn saved_networks(&self) -> Vec<String>;
    /// Connects to a saved network. This ends the hotspot.
    fn join(&self, network: &str) -> bool;
    fn leave(&self);
    fn hotspot_back(&self);
    /// How many more times to try to bring the hotspot back. Outlives this program, but not a restart of the computer,
    /// which brings it back by itself.
    fn owed(&self) -> u8;
    fn set_owed(&self, tries: u8);
    /// Shows the driver a message.
    fn message(&self, text: &str);
    fn installed(&self) -> Installed;
}
