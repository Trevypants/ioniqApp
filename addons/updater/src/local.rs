//! HTTP with programs on this computer.

use std::io::{Read, Write};
use std::net::{Ipv4Addr, SocketAddr, TcpStream};
use std::time::Duration;

/// The body of a complete answer with status 200. Anything else is none.
#[must_use]
pub fn request(port: u16, method: &str, path: &str, body: &str, limit: Duration) -> Option<String> {
    let address = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
    let length = body.len();
    let text = format!(
        "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\nContent-Length: {length}\r\n\r\n{body}"
    );
    let mut answer = Vec::new();
    TcpStream::connect_timeout(&address, limit)
        .and_then(|mut stream| {
            stream
                .set_read_timeout(Some(limit))
                .and_then(|()| stream.write_all(text.as_bytes()))
                .and_then(|()| stream.read_to_end(&mut answer))
        })
        .ok()?;
    let answer = String::from_utf8(answer).ok()?;
    let (head, body) = answer.split_once("\r\n\r\n").unwrap_or_default();
    let good = head.split(' ').nth(1) == Some("200");
    let length = format!("content-length: {}", body.len());
    let complete = head.lines().any(|line| line.eq_ignore_ascii_case(&length));
    (good && complete).then(|| body.to_owned())
}

/// A text as the value of a field in a form.
#[must_use]
pub fn encoded(text: &str) -> String {
    let parts: Vec<String> = text
        .bytes()
        .map(|byte| {
            if byte.is_ascii_alphanumeric() || b"-._~".contains(&byte) {
                char::from(byte).to_string()
            } else {
                format!("%{byte:02X}")
            }
        })
        .collect();
    parts.concat()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::{Served, Site, closed_port};
    use std::time::Instant;

    const SHORT: Duration = Duration::from_millis(300);

    #[test]
    fn asks_and_gets_the_body() {
        let site = Site::plain(|_| Served::ok("{\"ok\":true,\"name\":\"é\"}".as_bytes()));
        let answer = request(site.port(), "GET", "/api/status", "", SHORT);
        assert_eq!(answer.as_deref(), Some("{\"ok\":true,\"name\":\"é\"}"));
        let seen = &site.requests()[0];
        assert_eq!(
            (seen.method.as_str(), seen.path.as_str(), seen.body.as_str()),
            ("GET", "/api/status", "")
        );
    }

    #[test]
    fn sends_a_body() {
        let site = Site::plain(|_| Served::ok(b"{}"));
        assert!(request(site.port(), "POST", "/api/wifi/connect", "ssid=a", SHORT).is_some());
        let seen = &site.requests()[0];
        assert_eq!(
            (seen.method.as_str(), seen.body.as_str()),
            ("POST", "ssid=a")
        );
        assert!(!seen.headers.iter().any(|line| line.starts_with("origin")));
    }

    #[test]
    fn anything_but_a_good_answer_is_none() {
        let site = Site::plain(|path| match path {
            "/busy" => Served::status(503, b"{}"),
            "/early" => Served::ok(b"1234").announcing(9),
            _ => Served::ok(b"\xff\xfe"),
        });
        for path in ["/busy", "/early", "/no-text"] {
            assert_eq!(request(site.port(), "GET", path, "", SHORT), None, "{path}");
        }
        let closed: u16 = closed_port()
            .trim_matches(|c: char| !c.is_ascii_digit())
            .rsplit(':')
            .next()
            .expect("a port")
            .parse()
            .expect("a number");
        assert_eq!(request(closed, "GET", "/", "", SHORT), None);
    }

    #[test]
    fn does_not_wait_forever() {
        let site = Site::plain(|_| Served::ok(b"1234").announcing(9).then_waiting());
        let begin = Instant::now();
        assert_eq!(request(site.port(), "GET", "/", "", SHORT), None);
        assert!(begin.elapsed() < SHORT * 3);
    }

    #[test]
    fn a_name_survives_the_way_through_a_form() {
        assert_eq!(
            encoded("Net 5&x=%+\"é🚗 "),
            "Net%205%26x%3D%25%2B%22%C3%A9%F0%9F%9A%97%20"
        );
        assert_eq!(encoded("Plain-1.2_3~"), "Plain-1.2_3~");
    }
}
