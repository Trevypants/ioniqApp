//! Answers the page, on this computer only.

use std::io::{self, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use serde_json::{Value, json};

use crate::app::App;
use crate::store::Place;

/// Our page asks in much less.
const LONGEST_HEAD: usize = 4096;
/// How long somebody may say nothing.
const PATIENCE: Duration = Duration::from_secs(2);

/// Answers until the program ends.
pub fn serve(app: &Arc<App>, listener: &TcpListener) {
    for stream in listener.incoming().flatten() {
        let app = Arc::clone(app);
        // A connection that breaks is not worth a word: the page asks again
        thread::spawn(move || answer(&app, stream).unwrap_or_default());
    }
}

fn answer(app: &Arc<App>, mut stream: TcpStream) -> io::Result<()> {
    stream.set_read_timeout(Some(PATIENCE)).and_then(|()| head(&mut stream)).and_then(|head| {
        let (status, body) = respond(app, &head);
        let body = body.to_string();
        let length = body.len();
        let head = format!(
            "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {length}\r\nConnection: close\r\n\r\n"
        );
        stream.write_all(&[head.as_bytes(), body.as_bytes()].concat())
    })
}

/// Everything up to the empty line, or as much as is allowed.
fn head(stream: &mut dyn Read) -> io::Result<String> {
    let mut head = Vec::new();
    let mut block = [0; 1024];
    loop {
        let length = stream.read(&mut block)?;
        head.extend_from_slice(&block[..length]);
        let complete = head.windows(4).any(|end| end == b"\r\n\r\n");
        if complete || length == 0 || head.len() > LONGEST_HEAD {
            return Ok(String::from_utf8_lossy(&head).into_owned());
        }
    }
}

fn respond(app: &Arc<App>, head: &str) -> (&'static str, Value) {
    // Our page sends no Origin. A web page that is open somewhere always does
    let foreign = head
        .lines()
        .any(|line| line.to_ascii_lowercase().starts_with("origin:"));
    if foreign || head.len() > LONGEST_HEAD {
        return ("403 Forbidden", json!({}));
    }
    let mut words = head.split([' ', '\r']);
    let (method, path) = (
        words.next().unwrap_or_default(),
        words.next().unwrap_or_default(),
    );
    let order: Option<&dyn Fn()> = match path {
        "/state" => None,
        "/look" => Some(&|| {
            let app = Arc::clone(app);
            thread::spawn(move || app.look(true));
        }),
        "/stop" => Some(&|| app.stop()),
        "/install" => Some(&|| app.install(Place::Ready)),
        "/back" => Some(&|| app.install(Place::Before)),
        "/auto?on=1" => Some(&|| app.set_auto(true)),
        "/auto?on=0" => Some(&|| app.set_auto(false)),
        _ => return ("404 Not Found", json!({})),
    };
    if method != if order.is_some() { "POST" } else { "GET" } {
        return ("405 Method Not Allowed", json!({}));
    }
    if let Some(order) = order {
        order();
    }
    ("200 OK", app.view())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::{Running, Setup, release, wait_until};
    use std::time::Instant;

    struct Page {
        port: u16,
        running: Arc<Running>,
    }

    impl Page {
        fn of(setup: Setup) -> Self {
            let listener = TcpListener::bind("127.0.0.1:0").expect("a port");
            let port = listener.local_addr().expect("its address").port();
            let running = Arc::new(setup.app());
            let app = Arc::clone(&running.app);
            thread::spawn(move || serve(&app, &listener));
            Self { port, running }
        }

        /// The whole answer to these bytes.
        fn send(&self, text: &str) -> String {
            let mut stream = TcpStream::connect(("127.0.0.1", self.port)).expect("connected");
            stream.write_all(text.as_bytes()).expect("sent");
            let mut answer = String::new();
            stream.read_to_string(&mut answer).unwrap_or_default();
            answer
        }

        fn ask(&self, method: &str, path: &str) -> (String, Value) {
            let answer = self.send(&format!("{method} {path} HTTP/1.1\r\nHost: x\r\n\r\n"));
            let (head, body) = answer.split_once("\r\n\r\n").expect("a head and a body");
            let status = head.split(' ').nth(1).expect("a status").to_owned();
            (status, serde_json::from_str(body).unwrap_or_default())
        }

        fn wait(&self, doing: &str) -> Value {
            wait_until(&|| self.ask("GET", "/state").1["doing"] == doing);
            self.ask("GET", "/state").1
        }
    }

    #[test]
    fn shows_the_state() {
        let page = Page::of(Setup::new(&[]));
        let (status, view) = page.ask("GET", "/state");
        assert_eq!(status, "200");
        assert_eq!(view, page.running.app.view());
        let answer = page.send("GET /state HTTP/1.1\r\n\r\n").to_lowercase();
        assert!(answer.contains("\r\ncontent-type: application/json\r\n"));
        assert!(answer.contains("\r\nconnection: close\r\n"));
    }

    #[test]
    fn a_tap_on_look_answers_at_once_and_looks_meanwhile() {
        let page = Page::of(Setup::new(&["aio-v1.3.0"]));
        assert_eq!(page.ask("POST", "/look").0, "200");
        wait_until(&|| !page.running.app.view()["ready"].is_null());
        assert_eq!(page.wait("idle")["ready"]["version"], "1.3.0");
        assert_eq!(page.ask("POST", "/stop").0, "200");
    }

    #[test]
    fn switches_looking_by_itself() {
        let page = Page::of(Setup::new(&[]));
        assert_eq!(page.ask("POST", "/auto?on=0").1["auto"], false);
        assert_eq!(page.ask("POST", "/auto?on=1").1["auto"], true);
        assert_eq!(page.ask("POST", "/auto?on=maybe").0, "404");
    }

    #[test]
    fn a_tap_installs_or_goes_back() {
        for (path, place) in [("/install", Place::Ready), ("/back", Place::Before)] {
            let setup = Setup::new(&[]);
            setup.keep(place, &release("aio-v1.3.0", &setup.signer));
            let page = Page::of(setup);
            assert_eq!(page.ask("POST", path).1["doing"], "installing", "{path}");
        }
    }

    #[test]
    fn other_questions_are_refused() {
        let page = Page::of(Setup::new(&["aio-v1.3.0"]));
        assert_eq!(page.ask("GET", "/").0, "404");
        assert_eq!(page.ask("GET", "/look").0, "405");
        assert_eq!(page.ask("POST", "/state").0, "405");
        for bad in [
            "nonsense\r\n\r\n".to_owned(),
            format!("GET /state HTTP/1.1\r\nX: {}\r\n\r\n", "y".repeat(9000)),
        ] {
            assert!(
                !page.send(&bad).starts_with("HTTP/1.1 200"),
                "{}",
                &bad[..8]
            );
        }
        assert_eq!(page.running.car.did(), Vec::<String>::new());
    }

    #[test]
    fn a_web_page_cannot_give_orders() {
        let page = Page::of(Setup::new(&["aio-v1.3.0"]));
        for name in ["Origin", "origin", "ORIGIN"] {
            let answer = page.send(&format!(
                "POST /look HTTP/1.1\r\n{name}: http://example.org\r\n\r\n"
            ));
            assert!(answer.starts_with("HTTP/1.1 403"), "{answer}");
        }
        assert_eq!(page.running.car.did(), Vec::<String>::new());
    }

    #[test]
    fn someone_who_says_nothing_does_not_hold_up_others() {
        let page = Page::of(Setup::new(&[]));
        let mut silent = TcpStream::connect(("127.0.0.1", page.port)).expect("connected");
        let begin = Instant::now();
        assert_eq!(page.ask("GET", "/state").0, "200");
        assert!(begin.elapsed() < Duration::from_secs(1));
        silent.read_to_string(&mut String::new()).expect("closed");
        assert!(begin.elapsed() < Duration::from_secs(4));
    }
}
