//! The car itself, through the programs that are in it.

use std::ffi::{OsStr, OsString};
use std::fs;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use serde_json::Value;

use crate::car::{Car, Installed, Radio};
use crate::local::{encoded, request};
use crate::version::Version;

/// Where things are in the car.
#[derive(Clone, Debug)]
pub struct Places {
    /// Where IONIQ Tools answers.
    pub port: u16,
    /// Folders with programs, as in PATH.
    pub programs: OsString,
    /// Where the address of the session bus is.
    pub session: PathBuf,
    pub ioniq_tools: PathBuf,
    pub addiocable: PathBuf,
    /// The folder of this add-on.
    pub own: PathBuf,
    /// A folder that is empty after a restart.
    pub run: PathBuf,
}

/// The car itself.
#[derive(Clone, Debug)]
pub struct RealCar {
    places: Places,
}

impl RealCar {
    #[must_use]
    pub const fn new(places: Places) -> Self {
        Self { places }
    }

    /// What a program prints, if it ends well and in time.
    fn run(&self, program: &str, args: &[&OsStr], limit: Duration) -> Option<String> {
        let mut child = Command::new(program)
            .args(args)
            .env("PATH", &self.places.programs)
            .env("DBUS_SESSION_BUS_ADDRESS", self.session_bus())
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .ok()?;
        let end = Instant::now() + limit;
        while child.try_wait().is_ok_and(|status| status.is_none()) {
            if Instant::now() > end {
                child.kill().unwrap_or_default();
                // Programs that it started may still hold the other end
                child.stdout = None;
            }
            thread::sleep(Duration::from_millis(10));
        }
        let output = child.wait_with_output().ok();
        let output = output.filter(|output| output.status.success())?;
        String::from_utf8(output.stdout).ok()
    }

    fn owed_file(&self) -> PathBuf {
        self.places.run.join("updater-hotspot")
    }

    fn session_bus(&self) -> String {
        let variable =
            fs::read_to_string(self.places.session.join("session_appmgr.env")).unwrap_or_default();
        let address = variable
            .lines()
            .find_map(|line| line.strip_prefix("DBUS_SESSION_BUS_ADDRESS="));
        let plain =
            fs::read_to_string(self.places.session.join("session_appmgr")).unwrap_or_default();
        address
            .map(|address| address.trim_matches([';', '\'', '"', ' ']))
            .or_else(|| plain.lines().next())
            .unwrap_or_default()
            .to_owned()
    }

    fn ask(&self, method: &str, path: &str, body: &str, seconds: u64) -> Option<Value> {
        let answer = request(
            self.places.port,
            method,
            path,
            body,
            Duration::from_secs(seconds),
        )?;
        serde_json::from_str(&answer).ok()
    }

    fn status(&self) -> Option<Value> {
        self.ask("GET", "/api/status", "", 15)
    }
}

impl Car for RealCar {
    fn ignition(&self) -> Option<bool> {
        if self.session_bus().is_empty() {
            return None;
        }
        let args = [
            "--session",
            "--print-reply",
            "--reply-timeout=1500",
            "--dest=com.lge.hyundai.avn.appmanager",
            "/Information",
            "com.lge.avn.appmanager.info.ask_ign_status",
        ];
        let answer = self.run("dbus-send", &args.map(OsStr::new), Duration::from_secs(3))?;
        match answer.lines().last().unwrap_or_default().trim() {
            "int32 1" => Some(true),
            "int32 0" => Some(false),
            _ => None,
        }
    }

    fn parked(&self) -> Option<bool> {
        // No signal is known yet that says this for sure
        None
    }

    fn phone_connected(&self) -> bool {
        let status = self.status().unwrap_or_default();
        // On a network, the router would look like a guest
        if status["carplay"]["ap_active"] == false {
            return false;
        }
        let radio = status["wifi"]["iface"].as_str().unwrap_or("wlan0");
        let limit = Duration::from_secs(3);
        // The driver of the built-in radio only answers the first question, other radios only the second
        self.run("wl", &["-i", radio, "assoclist"].map(OsStr::new), limit)
            .map(|answer| answer.contains("assoclist"))
            .or_else(|| {
                let answer = self.run(
                    "iw",
                    &["dev", radio, "station", "dump"].map(OsStr::new),
                    limit,
                )?;
                Some(answer.contains("Station "))
            })
            .unwrap_or(true)
    }

    fn radio(&self) -> Radio {
        let Some(status) = self.status() else {
            return Radio::Unknown;
        };
        let (hotspot, wifi) = (&status["carplay"], &status["wifi"]);
        if hotspot["ap_active"] == true || hotspot["starting"] == true {
            Radio::Hotspot
        } else if wifi["mode"] == "client" && wifi["connected"] == true {
            Radio::Network
        } else {
            Radio::Off
        }
    }

    fn saved_networks(&self) -> Vec<String> {
        let answer = self
            .ask("GET", "/api/wifi/saved", "", 10)
            .unwrap_or_default();
        let networks = answer["networks"].as_array().into_iter().flatten();
        networks
            .filter_map(|one| one["ssid"].as_str())
            .map(str::to_owned)
            .collect()
    }

    fn join(&self, network: &str) -> bool {
        let body = format!("ssid={}&use_saved=1", encoded(network));
        let answer = self
            .ask("POST", "/api/wifi/connect", &body, 60)
            .unwrap_or_default();
        answer["ok"] == true
            && answer["ipv4"]
                .as_str()
                .is_some_and(|address| !address.is_empty())
    }

    fn leave(&self) {
        self.ask("POST", "/api/wifi/disconnect", "", 15);
    }

    fn hotspot_back(&self) {
        // This also switches on that the hotspot starts with the car. That is the driver's choice
        let status = self.status().unwrap_or_default();
        self.ask("POST", "/api/carplay/live-on", "", 45);
        if status["carplay"]["autostart"] == false {
            self.ask("POST", "/api/carplay/autostart-off", "", 15);
        }
    }

    fn owed(&self) -> u8 {
        fs::read_to_string(self.owed_file())
            .ok()
            .and_then(|tries| tries.parse().ok())
            .unwrap_or(0)
    }

    fn set_owed(&self, tries: u8) {
        fs::write(self.owed_file(), tries.to_string()).unwrap_or_default();
    }

    fn message(&self, text: &str) {
        let script = self.places.ioniq_tools.join("bin/ioniq-popup.sh");
        let args = [
            script.as_os_str(),
            OsStr::new("Updates"),
            OsStr::new(text),
            OsStr::new("10000"),
        ];
        self.run("/bin/sh", &args, Duration::from_mins(1));
    }

    fn installed(&self) -> Installed {
        let read = |path: PathBuf| fs::read_to_string(path).unwrap_or_default();
        let own: Value =
            serde_json::from_str(&read(self.places.own.join("release.json"))).unwrap_or_default();
        let bridge = read(self.places.addiocable.join("iap2_bridge.sh"));
        let version = bridge
            .lines()
            .find_map(|line| line.strip_prefix("ADDIO_VERSION="));
        Installed {
            version: own["version"].as_str().and_then(Version::parse),
            ioniq_tools: read(self.places.ioniq_tools.join("bin/version.txt"))
                .trim()
                .to_owned(),
            addiocable: version
                .and_then(|rest| rest.split_whitespace().next())
                .unwrap_or_default()
                .to_owned(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::{Served, Site};
    use std::fs;
    use std::os::unix::fs::PermissionsExt;
    use tempfile::TempDir;

    struct Setup {
        folder: TempDir,
        car: RealCar,
    }

    impl Setup {
        fn new() -> Self {
            Self::with_port(1)
        }

        fn with_port(port: u16) -> Self {
            let folder = tempfile::tempdir().expect("a folder");
            let at = |name: &str| {
                let path = folder.path().join(name);
                fs::create_dir_all(&path).expect("made");
                path
            };
            let places = Places {
                port,
                programs: at("bin").into_os_string(),
                session: at("tmp"),
                ioniq_tools: at("ioniqapp"),
                addiocable: at("iap2"),
                own: at("own"),
                run: at("run"),
            };
            at("ioniqapp/bin");
            Self {
                folder,
                car: RealCar::new(places),
            }
        }

        fn write(&self, name: &str, content: &str) {
            let path = self.folder.path().join(name);
            fs::write(&path, content).expect("written");
            fs::set_permissions(path, fs::Permissions::from_mode(0o755)).expect("a program");
        }

        fn read(&self, name: &str) -> String {
            fs::read_to_string(self.folder.path().join(name)).unwrap_or_default()
        }

        /// A stand-in that writes down how it was called.
        fn program(&self, name: &str, rest: &str) {
            let log = self.folder.path().join(format!("{name}.log"));
            let log = log.display();
            self.write(
                &format!("bin/{name}"),
                &format!("#!/bin/sh\nPATH=/usr/bin:/bin\nprintf '%s\\n' \"$DBUS_SESSION_BUS_ADDRESS\" \"$@\" > '{log}'\n{rest}\n"),
            );
        }
    }

    fn reply(value: &str) -> String {
        format!("echo 'method return sender=:1.5 -> dest=:1.9 reply_serial=2'; echo '   {value}'")
    }

    #[test]
    fn asks_the_app_manager_for_the_ignition() {
        let setup = Setup::new();
        setup.write("tmp/session_appmgr.env", "DBUS_SESSION_BUS_ADDRESS='unix:path=/tmp/a,guid=1';\nexport DBUS_SESSION_BUS_ADDRESS;\n");
        setup.program("dbus-send", &reply("int32 1"));
        assert_eq!(setup.car.ignition(), Some(true));
        assert_eq!(
            setup.read("dbus-send.log").lines().collect::<Vec<_>>(),
            [
                "unix:path=/tmp/a,guid=1",
                "--session",
                "--print-reply",
                "--reply-timeout=1500",
                "--dest=com.lge.hyundai.avn.appmanager",
                "/Information",
                "com.lge.avn.appmanager.info.ask_ign_status",
            ]
        );
        setup.program("dbus-send", &reply("int32 0"));
        assert_eq!(setup.car.ignition(), Some(false));
    }

    #[test]
    fn the_address_may_be_in_the_other_file() {
        let setup = Setup::new();
        setup.write("tmp/session_appmgr", "unix:abstract=/tmp/b\n");
        setup.program("dbus-send", &reply("int32 0"));
        assert_eq!(setup.car.ignition(), Some(false));
        assert!(
            setup
                .read("dbus-send.log")
                .starts_with("unix:abstract=/tmp/b\n")
        );
    }

    #[test]
    fn without_a_clear_answer_the_ignition_is_unknown() {
        let setup = Setup::new();
        setup.program("dbus-send", &reply("int32 1"));
        assert_eq!(setup.car.ignition(), None, "no address");
        setup.write("tmp/session_appmgr", "unix:abstract=/tmp/b\n");
        for answer in ["int32 2", "int32 -1", "string \"1\"", ""] {
            setup.program("dbus-send", &reply(answer));
            assert_eq!(setup.car.ignition(), None, "{answer}");
        }
        setup.program("dbus-send", "echo '   int32 1'; exit 1");
        assert_eq!(setup.car.ignition(), None, "an error");
        fs::remove_file(setup.folder.path().join("bin/dbus-send")).expect("removed");
        assert_eq!(setup.car.ignition(), None, "no program");
    }

    #[test]
    fn a_program_that_hangs_is_ended() {
        let setup = Setup::new();
        setup.program("slow", "exec sleep 5");
        let begin = Instant::now();
        assert_eq!(setup.car.run("slow", &[], Duration::from_millis(200)), None);
        assert!(begin.elapsed() < Duration::from_secs(2));
    }

    #[test]
    fn nothing_says_yet_that_the_car_is_parked() {
        assert_eq!(Setup::new().car.parked(), None);
    }

    fn status(json: &'static str) -> Site {
        Site::plain(move |_| Served::ok(json.as_bytes()))
    }

    #[test]
    fn knows_what_the_radio_does() {
        for (json, radio) in [
            (
                r#"{"carplay":{"ap_active":true,"starting":false},"wifi":{"mode":"ap","connected":true,"iface":"wlan0"}}"#,
                Radio::Hotspot,
            ),
            (
                r#"{"carplay":{"ap_active":false,"starting":true},"wifi":{"mode":"","connected":false,"iface":"wlan0"}}"#,
                Radio::Hotspot,
            ),
            (
                r#"{"carplay":{"ap_active":false,"starting":false},"wifi":{"mode":"client","connected":true,"iface":"wlan0"}}"#,
                Radio::Network,
            ),
            (
                r#"{"carplay":{"ap_active":false,"starting":false},"wifi":{"mode":"client","connected":false,"iface":"wlan0"}}"#,
                Radio::Off,
            ),
            ("{}", Radio::Off),
            ("nonsense", Radio::Unknown),
        ] {
            let site = status(json);
            assert_eq!(Setup::with_port(site.port()).car.radio(), radio, "{json}");
            assert_eq!(site.requests()[0].path, "/api/status");
        }
        assert_eq!(Setup::new().car.radio(), Radio::Unknown);
    }

    #[test]
    fn a_phone_is_connected_when_the_hotspot_has_a_guest() {
        let site = status(r#"{"carplay":{"ap_active":true},"wifi":{"iface":"wlan0"}}"#);
        let setup = Setup::with_port(site.port());
        setup.program("wl", "echo 'assoclist AA:BB:CC:DD:EE:01'");
        assert!(setup.car.phone_connected());
        assert_eq!(setup.read("wl.log"), "\n-i\nwlan0\nassoclist\n");
        setup.program("wl", "");
        assert!(!setup.car.phone_connected());
    }

    #[test]
    fn another_radio_is_asked_in_another_way() {
        let site = status(r#"{"carplay":{"ap_active":true},"wifi":{"iface":"wlan1"}}"#);
        let setup = Setup::with_port(site.port());
        setup.program("wl", "exit 1");
        setup.program("iw", "echo 'Station aa:bb:cc:dd:ee:01 (on wlan1)'");
        assert!(setup.car.phone_connected());
        assert_eq!(setup.read("iw.log"), "\ndev\nwlan1\nstation\ndump\n");
        setup.program("iw", "");
        assert!(!setup.car.phone_connected());
    }

    #[test]
    fn the_router_of_a_network_is_no_phone() {
        let site = status(r#"{"carplay":{"ap_active":false},"wifi":{"iface":"wlan1"}}"#);
        let setup = Setup::with_port(site.port());
        setup.program("iw", "echo 'Station aa:bb:cc:dd:ee:01 (on wlan1)'");
        assert!(!setup.car.phone_connected());
    }

    #[test]
    fn when_nobody_knows_a_phone_may_be_connected() {
        let setup = Setup::new();
        assert!(setup.car.phone_connected());
    }

    #[test]
    fn lists_the_saved_networks() {
        let site = status(
            r#"{"ok":true,"networks":[{"ssid":"Home \"5\"","has_psk":true},{"ssid":"é🚗 ","has_psk":true},{"x":1}]}"#,
        );
        let setup = Setup::with_port(site.port());
        assert_eq!(setup.car.saved_networks(), ["Home \"5\"", "é🚗 "]);
        assert_eq!(site.requests()[0].path, "/api/wifi/saved");
        assert_eq!(Setup::new().car.saved_networks(), Vec::<String>::new());
        assert_eq!(
            Setup::with_port(status("[]").port()).car.saved_networks(),
            Vec::<String>::new()
        );
    }

    #[test]
    fn joins_a_saved_network() {
        let site = status(r#"{"ok":true,"ipv4":"192.168.1.20"}"#);
        assert!(Setup::with_port(site.port()).car.join("Home & 5"));
        let seen = &site.requests()[0];
        assert_eq!(
            (seen.method.as_str(), seen.path.as_str()),
            ("POST", "/api/wifi/connect")
        );
        assert_eq!(seen.body, "ssid=Home%20%26%205&use_saved=1");
    }

    #[test]
    fn a_network_without_an_address_is_not_joined() {
        for json in [
            r#"{"ok":true,"ipv4":""}"#,
            r#"{"ok":false,"error":"assoc_failed"}"#,
            "x",
        ] {
            assert!(
                !Setup::with_port(status(json).port()).car.join("Home"),
                "{json}"
            );
        }
        assert!(!Setup::new().car.join("Home"));
    }

    fn asked(site: &Site) -> Vec<String> {
        let all = site.requests().into_iter();
        all.map(|one| format!("{} {}", one.method, one.path))
            .collect()
    }

    #[test]
    fn leaves_the_network() {
        let site = status("{}");
        Setup::with_port(site.port()).car.leave();
        assert_eq!(asked(&site), ["POST /api/wifi/disconnect"]);
    }

    #[test]
    fn brings_the_hotspot_back_and_leaves_its_setting_alone() {
        let (state, on, off) = (
            "GET /api/status",
            "POST /api/carplay/live-on",
            "POST /api/carplay/autostart-off",
        );
        for (answer, wanted) in [
            (r#"{"carplay":{"autostart":true}}"#, vec![state, on]),
            (r#"{"carplay":{"autostart":false}}"#, vec![state, on, off]),
        ] {
            let site = status(answer);
            Setup::with_port(site.port()).car.hotspot_back();
            assert_eq!(asked(&site), wanted);
        }
    }

    #[test]
    fn another_run_of_the_program_knows_that_the_hotspot_is_owed() {
        let setup = Setup::new();
        assert_eq!(setup.car.owed(), 0);
        setup.car.set_owed(3);
        assert_eq!(setup.car.clone().owed(), 3);
        assert_eq!(setup.read("run/updater-hotspot"), "3");
    }

    #[test]
    fn a_message_is_passed_on_as_it_is() {
        let setup = Setup::new();
        let log = setup.folder.path().join("popup.log");
        setup.write(
            "ioniqapp/bin/ioniq-popup.sh",
            &format!("#!/bin/sh\nprintf '%s\\n' \"$@\" > '{}'\n", log.display()),
        );
        setup.car.message("Version \"1.3.0\" is ready; $(rm -rf x)");
        assert_eq!(
            setup.read("popup.log"),
            "Updates\nVersion \"1.3.0\" is ready; $(rm -rf x)\n10000\n"
        );
    }

    #[test]
    fn reads_which_versions_are_in_the_car() {
        let setup = Setup::new();
        assert_eq!(setup.car.installed(), Installed::default());
        setup.write("own/release.json", r#"{"version":"aio-v1.3.0"}"#);
        setup.write("ioniqapp/bin/version.txt", "v2.8.66\n");
        setup.write("iap2/iap2_bridge.sh", "#!/bin/sh\nX=1\nADDIO_VERSION=car-v1.2.104-1   # set by the build\nADDIO_VERSION=other\n");
        let installed = setup.car.installed();
        assert_eq!(installed.version, Version::parse("aio-v1.3.0"));
        assert_eq!(installed.ioniq_tools, "v2.8.66");
        assert_eq!(installed.addiocable, "car-v1.2.104-1");
        setup.write("own/release.json", r#"{"version":"aio-test"}"#);
        assert_eq!(setup.car.installed().version, None);
    }
}
