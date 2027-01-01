//! The install zip: is it the right one, and can it be unpacked safely?

use std::borrow::Cow;
use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::path::{Component, Path};

use ring::digest::{Context, SHA256};
use zip::ZipArchive;

/// Ours has 127 files and 25 MB.
const MAX_FILES: usize = 2000;
const MAX_UNPACKED: u64 = 200 * 1024 * 1024;

/// Why a package cannot be used.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Problem {
    /// It is not what was published.
    Damaged,
    /// The car's own storage does not work with us: full, or not writable.
    Storage,
}

/// Compares the file with what the signed file says about it.
///
/// # Errors
///
/// When it is another file, or cannot be read.
pub fn check(zip: &Path, size: u64, sha256: &[u8; 32]) -> Result<(), Problem> {
    let mut sum = Context::new(&SHA256);
    let mut seen = 0;
    each_block(&mut open(zip)?, &mut |block| {
        seen += block.len() as u64;
        sum.update(block);
        Ok(())
    })?;
    if seen == size && sum.finish().as_ref() == sha256 {
        Ok(())
    } else {
        Err(Problem::Damaged)
    }
}

/// How many bytes the files in the zip need.
///
/// # Errors
///
/// When it is not a zip.
pub fn unpacked_size(zip: &Path) -> Result<u64, Problem> {
    let archive = archive(zip)?;
    u64::try_from(archive.decompressed_size().unwrap_or(u128::MAX)).map_err(|_| Problem::Damaged)
}

/// Unpacks into a new folder. An older one at that place is removed. After an error there is none.
///
/// # Errors
///
/// When something in the zip is not as it should be, or the storage is full.
pub fn unpack(zip: &Path, to: &Path) -> Result<(), Problem> {
    clear(to)?;
    unpack_into(zip, to).map_err(|problem| clear(to).err().unwrap_or(problem))
}

/// Removes a folder, if it is there.
///
/// # Errors
///
/// When it is still there afterwards.
pub fn clear(folder: &Path) -> Result<(), Problem> {
    match fs::remove_dir_all(folder) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => Err(Problem::Storage),
        _ => Ok(()),
    }
}

fn unpack_into(zip: &Path, to: &Path) -> Result<(), Problem> {
    let mut archive = archive(zip)?;
    if archive.len() > MAX_FILES || archive.index_for_name("payload.sh").is_none() {
        return Err(Problem::Damaged);
    }
    let mut left = MAX_UNPACKED;
    for index in 0..archive.len() {
        let mut entry = archive.by_index(index).map_err(|_| Problem::Damaged)?;
        let name = entry.name().ok().map(Cow::into_owned);
        let name = name
            .filter(|name| is_inside(name))
            .ok_or(Problem::Damaged)?;
        if !(entry.is_file() || entry.is_dir()) {
            return Err(Problem::Damaged);
        }
        let target = to.join(&name);
        let folder = if entry.is_dir() {
            Some(target.as_path())
        } else {
            target.parent()
        };
        folder
            .map_or(Ok(()), fs::create_dir_all)
            .map_err(|_| Problem::Storage)?;
        if entry.is_file() {
            let mut file = File::create(&target).map_err(|_| Problem::Storage)?;
            copy(&mut entry, &mut file, &mut left)?;
        }
    }
    Ok(())
}

/// Nothing that leads out of the folder it is unpacked in.
fn is_inside(name: &str) -> bool {
    !name.contains('\\')
        && Path::new(name)
            .components()
            .all(|part| matches!(part, Component::Normal(_)))
}

fn copy(from: &mut dyn Read, to: &mut dyn Write, left: &mut u64) -> Result<(), Problem> {
    each_block(from, &mut |block| {
        *left = left
            .checked_sub(block.len() as u64)
            .ok_or(Problem::Damaged)?;
        to.write_all(block).map_err(|_| Problem::Storage)
    })
}

fn each_block(
    from: &mut dyn Read,
    take: &mut dyn FnMut(&[u8]) -> Result<(), Problem>,
) -> Result<(), Problem> {
    let mut block = vec![0; 64 * 1024];
    loop {
        match from.read(&mut block) {
            Ok(0) => return Ok(()),
            Ok(length) => take(&block[..length])?,
            Err(_) => return Err(Problem::Damaged),
        }
    }
}

fn open(zip: &Path) -> Result<File, Problem> {
    File::open(zip).map_err(|_| Problem::Damaged)
}

fn archive(zip: &Path) -> Result<ZipArchive<File>, Problem> {
    ZipArchive::new(open(zip)?).map_err(|_| Problem::Damaged)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::{Entry, zip_of};
    use std::fs;
    use tempfile::TempDir;

    fn unpacked(entries: &[Entry]) -> (TempDir, Result<(), Problem>) {
        let folder = tempfile::tempdir().expect("a folder");
        let zip = folder.path().join("a.zip");
        fs::write(&zip, zip_of(entries)).expect("written");
        let result = unpack(&zip, &folder.path().join("work"));
        (folder, result)
    }

    #[test]
    fn a_zip_with_the_right_size_and_checksum_passes() {
        let folder = tempfile::tempdir().expect("a folder");
        let zip = folder.path().join("a.zip");
        fs::write(&zip, b"abc").expect("written");
        let sha256 = [
            0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea, 0x41, 0x41, 0x40, 0xde, 0x5d, 0xae,
            0x22, 0x23, 0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c, 0xb4, 0x10, 0xff, 0x61,
            0xf2, 0x00, 0x15, 0xad,
        ];
        assert_eq!(check(&zip, 3, &sha256), Ok(()));
        assert_eq!(check(&zip, 4, &sha256), Err(Problem::Damaged));
        assert_eq!(check(&zip, 3, &[0; 32]), Err(Problem::Damaged));
        assert_eq!(
            check(&folder.path().join("none.zip"), 3, &sha256),
            Err(Problem::Damaged)
        );
    }

    #[test]
    fn everything_in_the_zip_is_unpacked() {
        let (folder, result) = unpacked(&[
            Entry::File("payload.sh", b"#!/bin/sh\n"),
            Entry::Folder("iap2/"),
            Entry::File("iap2/deep/file", b"content"),
        ]);
        assert_eq!(result, Ok(()));
        let work = folder.path().join("work");
        assert_eq!(
            fs::read(work.join("payload.sh")).expect("there"),
            b"#!/bin/sh\n"
        );
        assert_eq!(
            fs::read(work.join("iap2/deep/file")).expect("there"),
            b"content"
        );
    }

    #[test]
    fn an_older_folder_is_replaced() {
        let folder = tempfile::tempdir().expect("a folder");
        let work = folder.path().join("work");
        fs::create_dir(&work).expect("made");
        fs::write(work.join("old"), b"old").expect("written");
        let zip = folder.path().join("a.zip");
        fs::write(&zip, zip_of(&[Entry::File("payload.sh", b"")])).expect("written");
        assert_eq!(unpack(&zip, &work), Ok(()));
        assert!(!work.join("old").exists());
    }

    #[test]
    fn a_zip_that_could_do_harm_is_refused_and_leaves_nothing() {
        let payload = Entry::File("payload.sh", b"");
        for bad in [
            Entry::File("../outside", b"x"),
            Entry::File("/outside", b"x"),
            Entry::File("a/../../outside", b"x"),
            Entry::Link("link", "/rw_data"),
        ] {
            let (folder, result) = unpacked(&[payload, bad]);
            assert_eq!(result, Err(Problem::Damaged), "{bad:?}");
            assert!(!folder.path().join("work").exists(), "{bad:?}");
            assert!(!folder.path().join("outside").exists(), "{bad:?}");
        }
    }

    #[test]
    fn a_zip_without_an_installer_is_refused() {
        for entries in [&[][..], &[Entry::File("folder/payload.sh", b"")]] {
            let (folder, result) = unpacked(entries);
            assert_eq!(result, Err(Problem::Damaged));
            assert!(!folder.path().join("work").exists());
        }
    }

    #[test]
    fn a_file_that_is_no_zip_is_refused() {
        let folder = tempfile::tempdir().expect("a folder");
        let zip = folder.path().join("a.zip");
        fs::write(&zip, b"<html>Please log in</html>").expect("written");
        assert_eq!(
            unpack(&zip, &folder.path().join("work")),
            Err(Problem::Damaged)
        );
        assert_eq!(unpacked_size(&zip), Err(Problem::Damaged));
    }

    #[test]
    fn too_many_files_are_refused() {
        let names: Vec<String> = (0..=MAX_FILES).map(|n| format!("f{n}")).collect();
        let mut entries = vec![Entry::File("payload.sh", b"")];
        entries.extend(names.iter().map(|name| Entry::File(name, b"")));
        assert_eq!(unpacked(&entries).1, Err(Problem::Damaged));
    }

    #[test]
    fn a_zip_that_grows_beyond_what_it_says_is_stopped() {
        let mut source: &[u8] = &[7; 1000];
        let mut left = 999;
        assert_eq!(
            copy(&mut source, &mut Vec::new(), &mut left),
            Err(Problem::Damaged)
        );
        let mut source: &[u8] = &[7; 1000];
        let mut left = 1000;
        assert_eq!(copy(&mut source, &mut Vec::new(), &mut left), Ok(()));
        assert_eq!(left, 0);
    }

    #[test]
    fn a_disk_that_fills_up_is_not_called_damage() {
        let mut source: &[u8] = &[7; 1000];
        let mut small: &mut [u8] = &mut [0; 10];
        assert_eq!(
            copy(&mut source, &mut small, &mut 1000),
            Err(Problem::Storage)
        );
    }

    #[test]
    fn a_zip_that_contradicts_itself_is_refused() {
        for entries in [
            [
                Entry::File("payload.sh", b""),
                Entry::File("payload.sh/x", b""),
            ],
            [Entry::Folder("payload.sh/"), Entry::File("payload.sh", b"")],
        ] {
            let (folder, result) = unpacked(&entries);
            assert!(result.is_err(), "{entries:?}");
            assert!(!folder.path().join("work").exists());
        }
    }

    #[test]
    fn a_zip_with_a_damaged_middle_is_refused() {
        let folder = tempfile::tempdir().expect("a folder");
        let zip = folder.path().join("a.zip");
        let whole = zip_of(&[Entry::File("payload.sh", &[b'x'; 500])]);
        for place in [0, 45] {
            let mut bytes = whole.clone();
            bytes[place] ^= 0xff;
            fs::write(&zip, bytes).expect("written");
            assert_eq!(
                unpack(&zip, &folder.path().join("work")),
                Err(Problem::Damaged),
                "{place}"
            );
        }
    }

    #[test]
    fn a_file_that_cannot_be_read_is_damaged() {
        let folder = tempfile::tempdir().expect("a folder");
        assert_eq!(check(folder.path(), 0, &[0; 32]), Err(Problem::Damaged));
        assert_eq!(
            unpacked_size(&folder.path().join("none")),
            Err(Problem::Damaged)
        );
    }

    #[test]
    fn a_place_that_cannot_be_used_is_not_called_damage() {
        let folder = tempfile::tempdir().expect("a folder");
        let zip = folder.path().join("a.zip");
        fs::write(&zip, zip_of(&[Entry::File("payload.sh", b"x")])).expect("written");
        let nowhere = folder.path().join("a.zip/work");
        assert_eq!(unpack(&zip, &nowhere), Err(Problem::Storage));
    }

    #[test]
    fn says_how_much_room_it_needs() {
        let folder = tempfile::tempdir().expect("a folder");
        let zip = folder.path().join("a.zip");
        fs::write(
            &zip,
            zip_of(&[
                Entry::File("payload.sh", b"12345"),
                Entry::File("b", b"678"),
            ]),
        )
        .expect("written");
        assert_eq!(unpacked_size(&zip), Ok(8));
    }
}
