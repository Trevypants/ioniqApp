//! The signed file that says which zip belongs to a release.

use ring::signature::{ED25519, UnparsedPublicKey};
use serde::Deserialize;

use crate::version::Version;

/// The largest zip that is fetched. Ours is about 8 MB.
const MAX_SIZE: u64 = 64 * 1024 * 1024;

/// Why a signed file is not used.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refused {
    /// It was not signed by our release job, or it was changed afterwards.
    Signature,
    /// It is ours, but this program cannot use it.
    Content,
}

/// What belongs to one release.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Manifest {
    pub version: Version,
    pub zip: String,
    pub size: u64,
    pub sha256: [u8; 32],
    pub ioniq_tools: String,
    pub addiocable: String,
    pub notes: String,
}

#[derive(Deserialize)]
struct Content {
    format: u32,
    version: String,
    zip: String,
    size: u64,
    sha256: String,
    ioniq_tools: String,
    addiocable: String,
    notes: String,
}

impl Manifest {
    /// Checks the signature over the exact bytes, then reads them.
    ///
    /// # Errors
    ///
    /// When the file is not signed with `key`, or its content is not as it should be.
    pub fn verify(json: &[u8], signature: &[u8], key: &[u8; 32]) -> Result<Self, Refused> {
        UnparsedPublicKey::new(&ED25519, key)
            .verify(json, signature)
            .map_err(|_| Refused::Signature)?;
        serde_json::from_slice(json)
            .ok()
            .and_then(Self::from_content)
            .ok_or(Refused::Content)
    }

    fn from_content(content: Content) -> Option<Self> {
        let version = Version::parse(&content.version)?;
        let usable = content.format == 1
            && content.zip == format!("{version}-USB-Install.zip")
            && (1..=MAX_SIZE).contains(&content.size);
        usable.then_some(Self {
            version,
            sha256: bytes_from_hex(&content.sha256)?,
            zip: content.zip,
            size: content.size,
            ioniq_tools: content.ioniq_tools,
            addiocable: content.addiocable,
            notes: content.notes,
        })
    }
}

fn bytes_from_hex(text: &str) -> Option<[u8; 32]> {
    let digits: Vec<u8> = text
        .chars()
        .map(|digit| {
            digit
                .to_digit(16)
                .and_then(|value| u8::try_from(value).ok())
        })
        .collect::<Option<_>>()?;
    let bytes: Vec<u8> = digits
        .chunks(2)
        .map(|pair| pair.iter().fold(0, |byte, digit| byte << 4 | digit))
        .collect();
    (digits.len() == 64)
        .then(|| bytes.try_into().ok())
        .flatten()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::Signer;
    use serde_json::{Value, json};

    fn good() -> Value {
        json!({
            "format": 1,
            "version": "aio-v1.3.0",
            "zip": "aio-v1.3.0-USB-Install.zip",
            "size": 8_123_456,
            "sha256": "ab".repeat(32),
            "ioniq_tools": "v2.8.66",
            "addiocable": "car-v1.2.104-1",
            "notes": "A tile for updates",
        })
    }

    fn verify(content: &Value) -> Result<Manifest, Refused> {
        let signer = Signer::new();
        let json = content.to_string().into_bytes();
        Manifest::verify(&json, &signer.sign(&json), &signer.public())
    }

    #[test]
    fn a_signed_file_is_read() {
        let manifest = verify(&good()).expect("accepted");
        assert_eq!(manifest.version.to_string(), "aio-v1.3.0");
        assert_eq!(manifest.zip, "aio-v1.3.0-USB-Install.zip");
        assert_eq!(manifest.size, 8_123_456);
        assert_eq!(manifest.sha256, [0xab; 32]);
        assert_eq!(manifest.ioniq_tools, "v2.8.66");
        assert_eq!(manifest.addiocable, "car-v1.2.104-1");
        assert_eq!(manifest.notes, "A tile for updates");
    }

    #[test]
    fn one_changed_byte_is_refused() {
        let signer = Signer::new();
        let mut json = good().to_string().into_bytes();
        let signature = signer.sign(&json);
        json[20] ^= 1;
        assert_eq!(
            Manifest::verify(&json, &signature, &signer.public()),
            Err(Refused::Signature)
        );
    }

    #[test]
    fn the_signature_of_another_key_is_refused() {
        let json = good().to_string().into_bytes();
        let signature = Signer::new().sign(&json);
        assert_eq!(
            Manifest::verify(&json, &signature, &Signer::new().public()),
            Err(Refused::Signature)
        );
    }

    #[test]
    fn a_signature_that_is_too_short_is_refused() {
        let signer = Signer::new();
        let json = good().to_string().into_bytes();
        let signature = signer.sign(&json);
        assert_eq!(
            Manifest::verify(&json, &signature[..63], &signer.public()),
            Err(Refused::Signature)
        );
    }

    #[test]
    fn the_signature_is_checked_before_the_content_is_read() {
        let signer = Signer::new();
        assert_eq!(
            Manifest::verify(b"nonsense", &[0; 64], &signer.public()),
            Err(Refused::Signature)
        );
        let signature = signer.sign(b"nonsense");
        assert_eq!(
            Manifest::verify(b"nonsense", &signature, &signer.public()),
            Err(Refused::Content)
        );
    }

    #[test]
    fn signed_content_that_makes_no_sense_is_refused() {
        for (field, value) in [
            ("format", json!(2)),
            ("version", json!("v1.3.0")),
            ("zip", json!("aio-v1.2.0-USB-Install.zip")),
            ("zip", json!("../aio-v1.3.0-USB-Install.zip")),
            ("size", json!(0)),
            ("size", json!(64 * 1024 * 1024 + 1)),
            ("sha256", json!("ab".repeat(31))),
            ("sha256", json!("zz".repeat(32))),
            ("sha256", json!("é".repeat(32))),
            ("notes", json!(7)),
        ] {
            let mut content = good();
            content[field] = value.clone();
            assert_eq!(verify(&content), Err(Refused::Content), "{field}: {value}");
        }
    }
}
