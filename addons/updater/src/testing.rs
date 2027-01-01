//! Helpers for tests.

use std::io::{Cursor, Write};

use ring::rand::SystemRandom;
use ring::signature::{Ed25519KeyPair, KeyPair};
use zip::ZipWriter;
use zip::write::SimpleFileOptions;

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
