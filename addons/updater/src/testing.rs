//! Helpers for tests.

use std::collections::HashMap;
use std::fs;
use std::io::{Cursor, Read, Write};
use std::net::TcpListener;
use std::os::unix::fs::PermissionsExt;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use ring::rand::SystemRandom;
use ring::signature::{Ed25519KeyPair, KeyPair};
use rustls::{ServerConfig, ServerConnection, StreamOwned};
use serde_json::{Value, json};
use tempfile::TempDir;
use zip::ZipWriter;
use zip::write::SimpleFileOptions;

use crate::app::App;
use crate::car::{Car, Installed, Radio};
use crate::install::Installer;
use crate::store::{Place, Store};
use crate::version::Version;
use crate::web::{Stop, Trouble, Web};

/// Signs as the release job does.
pub struct Signer(Ed25519KeyPair);

impl Signer {
    pub fn new() -> Self {
        let secret = Ed25519KeyPair::generate_pkcs8(&SystemRandom::new()).expect("a key");
        Self(Ed25519KeyPair::from_pkcs8(secret.as_ref()).expect("a key pair"))
    }

    pub fn sign(&self, content: &[u8]) -> Vec<u8> {
        self.0.sign(content).as_ref().to_vec()
    }

    pub fn public(&self) -> [u8; 32] {
        self.0.public_key().as_ref().try_into().expect("32 bytes")
    }
}

/// Something in a zip.
#[derive(Clone, Copy, Debug)]
pub enum Entry<'a> {
    File(&'a str, &'a [u8]),
    Folder(&'a str),
    Link(&'a str, &'a str),
}

pub fn zip_of(entries: &[Entry]) -> Vec<u8> {
    let mut zip = ZipWriter::new(Cursor::new(Vec::new()));
    let options = SimpleFileOptions::default();
    for entry in entries {
        match entry {
            Entry::File(name, content) => {
                zip.start_file(*name, options).expect("a file");
                zip.write_all(content).expect("its content");
            }
            Entry::Folder(name) => zip.add_directory(*name, options).expect("a folder"),
            Entry::Link(name, target) => zip.add_symlink(*name, *target, options).expect("a link"),
        }
    }
    zip.finish().expect("a zip").into_inner()
}

/// A release as it is published: the zip, and the signed file about it.
pub struct Release {
    pub zip: Vec<u8>,
    pub json: Vec<u8>,
    pub signature: Vec<u8>,
}

pub fn release(version: &str, signer: &Signer) -> Release {
    release_with(
        version,
        signer,
        &[Entry::File("payload.sh", b"#!/bin/sh\n")],
    )
}

pub fn release_with(version: &str, signer: &Signer, entries: &[Entry]) -> Release {
    let zip = zip_of(entries);
    let sum = ring::digest::digest(&ring::digest::SHA256, &zip);
    let hex = sum
        .as_ref()
        .iter()
        .fold(String::new(), |hex, byte| hex + &format!("{byte:02x}"));
    let json = json!({
        "format": 1,
        "version": version,
        "zip": format!("{version}-USB-Install.zip"),
        "size": zip.len(),
        "sha256": hex,
        "ioniq_tools": "v2.8.66",
        "addiocable": "car-v1.2.104-1",
        "notes": format!("What is new in {version}"),
    })
    .to_string()
    .into_bytes();
    Release {
        signature: signer.sign(&json),
        zip,
        json,
    }
}

/// GitHub, as far as we use it.
#[derive(Default)]
pub struct FakeGithub {
    releases: Vec<Value>,
    files: HashMap<String, Vec<u8>>,
    page: Option<Vec<u8>>,
    asked: AtomicUsize,
    fails: Option<(usize, Trouble)>,
}

impl FakeGithub {
    pub fn publish(&mut self, release: &Release) {
        let json: Value = serde_json::from_slice(&release.json).expect("its signed file");
        self.publish_as(json["version"].as_str().expect("a version"), release);
    }

    pub fn publish_as(&mut self, tag: &str, release: &Release) {
        let assets = [
            ("USB-Install.zip", &release.zip),
            ("update.json", &release.json),
            ("update.json.sig", &release.signature),
        ]
        .map(|(ending, content)| {
            let name = format!("{tag}-{ending}");
            let url = format!("https://github.com/{name}");
            self.files.insert(url.clone(), content.clone());
            json!({"name": name, "browser_download_url": url})
        });
        self.releases
            .push(json!({"tag_name": tag, "draft": false, "prerelease": false, "assets": assets}));
    }

    /// Changes the release that was published last.
    pub fn change(&mut self, change: fn(&mut Value)) {
        change(self.releases.last_mut().expect("a release"));
    }

    /// Answers the question for the releases with this.
    pub fn say(&mut self, page: &[u8]) {
        self.page = Some(page.to_vec());
    }

    /// The request with this number, from 0, goes wrong.
    pub fn fail_at(&mut self, number: usize, trouble: Trouble) {
        self.fails = Some((number, trouble));
    }
}

impl Web for FakeGithub {
    fn get(&self, url: &str, limit: u64, stop: &Stop, to: &mut dyn Write) -> Result<(), Trouble> {
        assert!(!stop.is_set(), "nothing is fetched after a stop");
        let number = self.asked.fetch_add(1, Ordering::Relaxed);
        if let Some((_, trouble)) = self.fails.filter(|(fails, _)| *fails == number) {
            return Err(trouble);
        }
        let releases = self
            .page
            .clone()
            .unwrap_or_else(|| json!(self.releases).to_string().into_bytes());
        let content = self.files.get(url).unwrap_or(&releases);
        if content.len() as u64 > limit {
            return Err(Trouble::Odd);
        }
        to.write_all(content).or(Err(Trouble::Storage))
    }
}

/// An answer of a [`Site`].
pub struct Served {
    status: u16,
    body: Vec<u8>,
    announced: usize,
    to: Option<&'static str>,
    waits: bool,
}

impl Served {
    pub fn status(status: u16, body: &[u8]) -> Self {
        Self {
            status,
            body: body.to_vec(),
            announced: body.len(),
            to: None,
            waits: false,
        }
    }

    pub fn ok(body: &[u8]) -> Self {
        Self::status(200, body)
    }

    pub fn to(path: &'static str) -> Self {
        Self {
            to: Some(path),
            ..Self::status(302, b"")
        }
    }

    pub fn announcing(self, length: usize) -> Self {
        Self {
            announced: length,
            ..self
        }
    }

    pub fn then_waiting(self) -> Self {
        Self {
            waits: true,
            ..self
        }
    }
}

/// How the certificate of a [`Site`] fits today.
#[derive(Clone, Copy, Debug)]
pub enum Tls {
    Good,
    Expired,
    NotYetValid,
}

impl Tls {
    fn years(self) -> (i32, i32) {
        match self {
            Self::Good => (2020, 2090),
            Self::Expired => (2020, 2021),
            Self::NotYetValid => (2089, 2090),
        }
    }
}

#[derive(Clone, Debug)]
pub struct Request {
    pub method: String,
    pub path: String,
    pub headers: Vec<String>,
    pub body: String,
}

/// A real web server on this computer.
pub struct Site {
    port: u16,
    authority: Vec<u8>,
    requests: Arc<Mutex<Vec<Request>>>,
}

impl Site {
    pub fn plain(answer: impl Fn(&str) -> Served + Send + Sync + 'static) -> Self {
        Self::start(Vec::new(), None, Box::new(answer))
    }

    pub fn secure(tls: Tls, answer: impl Fn(&str) -> Served + Send + Sync + 'static) -> Self {
        let years = tls.years();
        let mut params =
            rcgen::CertificateParams::new(vec!["127.0.0.1".to_owned()]).expect("a name");
        params.not_before = rcgen::date_time_ymd(years.0, 1, 1);
        params.not_after = rcgen::date_time_ymd(years.1, 1, 1);
        let key = rcgen::KeyPair::generate().expect("a key");
        let certificate = params
            .self_signed(&key)
            .expect("a certificate")
            .der()
            .clone();
        #[expect(
            deprecated,
            reason = "without post-quantum algorithms is good enough for a test"
        )]
        let config =
            ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
                .with_safe_default_protocol_versions()
                .expect("versions of TLS")
                .with_no_client_auth()
                .with_single_cert(
                    vec![certificate.clone()],
                    key.serialize_der().try_into().expect("its key"),
                )
                .expect("a server");
        Self::start(
            certificate.to_vec(),
            Some(Arc::new(config)),
            Box::new(answer),
        )
    }

    fn start(authority: Vec<u8>, tls: Option<Arc<ServerConfig>>, answer: Box<Answer>) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").expect("a port");
        let port = listener.local_addr().expect("its address").port();
        let requests = Arc::new(Mutex::new(Vec::new()));
        let seen = Arc::clone(&requests);
        thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                if let Some(config) = &tls {
                    let server = ServerConnection::new(Arc::clone(config)).expect("a connection");
                    serve(
                        Box::new(StreamOwned::new(server, stream)),
                        port,
                        &seen,
                        &answer,
                    );
                } else {
                    serve(Box::new(stream), port, &seen, &answer);
                }
            }
        });
        Self {
            port,
            authority,
            requests,
        }
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    pub fn url(&self, path: &str) -> String {
        let scheme = if self.authority.is_empty() {
            "http"
        } else {
            "https"
        };
        format!("{scheme}://127.0.0.1:{}{path}", self.port)
    }

    pub fn authority(&self) -> Vec<u8> {
        self.authority.clone()
    }

    pub fn requests(&self) -> Vec<Request> {
        self.requests.lock().expect("the requests").clone()
    }
}

/// An address where nobody listens.
pub fn closed_port() -> String {
    let listener = TcpListener::bind("127.0.0.1:0").expect("a port");
    format!("http://{}/", listener.local_addr().expect("its address"))
}

type Answer = dyn Fn(&str) -> Served + Send + Sync;

trait Line: Read + Write {}

impl<T: Read + Write> Line for T {}

fn serve(
    mut stream: Box<dyn Line>,
    port: u16,
    seen: &Mutex<Vec<Request>>,
    answer: &dyn Fn(&str) -> Served,
) {
    let mut head = Vec::new();
    let mut byte = [0];
    while !head.ends_with(b"\r\n\r\n") && stream.read(&mut byte).is_ok_and(|length| length == 1) {
        head.push(byte[0]);
    }
    let head = String::from_utf8_lossy(&head).into_owned();
    let mut lines = head.lines().filter(|line| !line.is_empty());
    let mut first = lines
        .next()
        .unwrap_or_default()
        .split(' ')
        .map(str::to_owned);
    let (method, path) = (
        first.next().unwrap_or_default(),
        first.next().unwrap_or_default(),
    );
    let headers: Vec<String> = lines.map(str::to_lowercase).collect();
    let length = headers
        .iter()
        .find_map(|line| line.strip_prefix("content-length: "));
    let mut body = vec![0; length.map_or(0, |length| length.parse().expect("a number"))];
    stream.read_exact(&mut body).expect("the whole body");
    let body = String::from_utf8(body).expect("text");
    let served = answer(&path);
    let request = Request {
        method,
        path,
        headers,
        body,
    };
    seen.lock().expect("the requests").push(request);
    let to = served.to.map_or(String::new(), |to| {
        format!("location: http://127.0.0.1:{port}{to}\r\n")
    });
    let head = format!(
        "HTTP/1.1 {} X\r\ncontent-length: {}\r\nconnection: close\r\n{to}\r\n",
        served.status, served.announced
    );
    let whole = [head.as_bytes(), &served.body].concat();
    // The test may end as soon as the last byte is there, so nothing may follow it
    let last = whole.len() - 1;
    if served.waits {
        // Stays open, and nothing more comes
        let stream = Box::leak(stream);
        return stream.write_all(&whole).unwrap_or_default();
    }
    stream.write_all(&whole[..last]).unwrap_or_default();
    stream
        .write_all(&whole[last..])
        .and_then(|()| stream.flush())
        .unwrap_or_default();
}

/// A car that writes down what it is told to do.
pub struct FakeCar {
    pub ignition: Mutex<Option<bool>>,
    pub parked: Option<bool>,
    /// How many times it says that it is parked, before it drives off.
    pub parked_for: Mutex<u8>,
    pub phone: bool,
    pub radio: Radio,
    pub saved: Vec<&'static str>,
    pub in_range: &'static str,
    pub installed: Mutex<Installed>,
    /// Somebody stops the work while it connects.
    pub stopped_while_joining: Option<Stop>,
    /// How many times the hotspot does not come back.
    pub hotspot_fails: Mutex<u8>,
    pub owed_while_joining: Mutex<u8>,
    pub owed: Mutex<u8>,
    /// What we made of the radio.
    pub changed: Mutex<Option<Radio>>,
    pub did: Mutex<Vec<String>>,
}

impl FakeCar {
    pub fn with(version: &str) -> Self {
        Self {
            ignition: Mutex::new(Some(false)),
            parked: Some(true),
            parked_for: Mutex::new(u8::MAX),
            phone: false,
            radio: Radio::Hotspot,
            saved: vec!["Work", "Home"],
            in_range: "Home",
            installed: Mutex::new(Installed {
                version: Version::parse(version),
                ioniq_tools: "v2.8.66".into(),
                addiocable: "car-v1.2.104-1".into(),
            }),
            stopped_while_joining: None,
            hotspot_fails: Mutex::default(),
            owed_while_joining: Mutex::default(),
            owed: Mutex::default(),
            changed: Mutex::default(),
            did: Mutex::default(),
        }
    }

    pub fn did(&self) -> Vec<String> {
        self.did.lock().expect("the list").clone()
    }

    fn note(&self, what: String) {
        self.did.lock().expect("the list").push(what);
    }
}

impl Car for FakeCar {
    fn ignition(&self) -> Option<bool> {
        *self.ignition.lock().expect("the ignition")
    }

    fn parked(&self) -> Option<bool> {
        let mut left = self.parked_for.lock().expect("a number");
        let still = *left > 0;
        *left = left.saturating_sub(1);
        self.parked.map(|parked| parked && still)
    }

    fn phone_connected(&self) -> bool {
        self.phone
    }

    fn radio(&self) -> Radio {
        self.changed
            .lock()
            .expect("the radio")
            .unwrap_or(self.radio)
    }

    fn saved_networks(&self) -> Vec<String> {
        self.saved.iter().map(|name| (*name).to_owned()).collect()
    }

    fn join(&self, network: &str) -> bool {
        self.note(format!("join {network}"));
        let joined = network == self.in_range;
        let radio = if joined { Radio::Network } else { Radio::Off };
        *self.changed.lock().expect("the radio") = Some(radio);
        *self.owed_while_joining.lock().expect("a number") = self.owed();
        self.stopped_while_joining.iter().for_each(Stop::set);
        joined
    }

    fn leave(&self) {
        self.note("leave".into());
    }

    fn hotspot_back(&self) {
        self.note("hotspot".into());
        let mut fails = self.hotspot_fails.lock().expect("a number");
        *self.changed.lock().expect("the radio") = (*fails > 0).then_some(Radio::Off);
        *fails = fails.saturating_sub(1);
    }

    fn owed(&self) -> u8 {
        *self.owed.lock().expect("a number")
    }

    fn set_owed(&self, tries: u8) {
        *self.owed.lock().expect("a number") = tries;
    }

    fn message(&self, text: &str) {
        self.note(format!("message {text}"));
    }

    fn installed(&self) -> Installed {
        self.installed.lock().expect("the versions").clone()
    }
}

/// The time in tests of the whole program.
pub const NOW: u64 = 1_800_000_000;

/// Everything that the program needs, before it starts.
pub struct Setup {
    pub folder: TempDir,
    pub signer: Signer,
    pub car: FakeCar,
    pub github: FakeGithub,
}

impl Setup {
    pub fn new(published: &[&str]) -> Self {
        let signer = Signer::new();
        let mut github = FakeGithub::default();
        for name in published {
            github.publish(&release(name, &signer));
        }
        let folder = tempfile::tempdir().expect("a folder");
        for name in ["proc", "run"] {
            fs::create_dir(folder.path().join(name)).expect("made");
        }
        let program = folder.path().join("updater");
        fs::write(&program, "#!/bin/sh\nexit 0\n").expect("written");
        fs::set_permissions(program, fs::Permissions::from_mode(0o755)).expect("a program");
        Self {
            folder,
            signer,
            car: FakeCar::with("aio-v1.2.0"),
            github,
        }
    }

    pub fn store(&self) -> Store {
        Store::open(self.folder.path().join("updates"), self.signer.public()).expect("a store")
    }

    pub fn keep(&self, place: Place, release: &Release) {
        let store = self.store();
        let incoming = store.incoming().expect("a folder");
        fs::write(incoming.zip(), &release.zip).expect("written");
        fs::write(incoming.json(), &release.json).expect("written");
        fs::write(incoming.signature(), &release.signature).expect("written");
        store.keep(place).expect("kept");
    }

    pub fn app(self) -> Running {
        let at = |name: &str| self.folder.path().join(name);
        let installer = Installer {
            processes: at("proc"),
            run: at("run"),
            program: at("updater"),
            start: at("run.sh"),
            patience: Duration::ZERO,
        };
        let store = self.store();
        let car = Arc::new(self.car);
        let app = App::new(
            Arc::<FakeCar>::clone(&car),
            Box::new(self.github),
            store,
            installer,
            || NOW,
        );
        Running {
            app: Arc::new(app),
            car,
            folder: self.folder,
        }
    }
}

/// The program, and the car that it runs in.
pub struct Running {
    pub app: Arc<App>,
    pub car: Arc<FakeCar>,
    pub folder: TempDir,
}

impl std::ops::Deref for Running {
    type Target = App;

    fn deref(&self) -> &App {
        &self.app
    }
}

/// Waits until it is so, for ten seconds at most. The same lines run however long it takes.
pub fn wait_until(is_so: &dyn Fn() -> bool) {
    let mut looks = std::iter::repeat_with(|| {
        thread::sleep(Duration::from_millis(5));
        is_so()
    });
    assert!(looks.by_ref().take(2000).any(|so| so), "waited in vain");
}
