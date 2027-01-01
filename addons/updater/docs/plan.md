# Updates over Wi-Fi: plan

Issue: #16

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The car finds, fetches and checks a signed release by itself after a drive, and installs it parked after one tap.

**Architecture:** One static Rust binary, `updater`: `serve` (rules, looking, loopback server for the page) and `install` (a process of its own that runs the zip's `payload.sh`). Rules are pure modules. The car sits behind the trait `Car`, the network behind `Web`. The page and `run.sh` hold no rules.

**Tech Stack:** Rust 2024 (1.100.1), `ureq` 3 with `rustls`, `ring`, `webpki-roots`, `zip` (deflate only), `serde_json`, `rustix` (fs), QtQuick 2.4 in ES5, POSIX sh, GitHub Actions.

**Spec:** `addons/updater/docs/design.md`

## Global Constraints

- New files only, under `addons/` and `.github/workflows/`. No file of the original project is edited.
- Target `x86_64-unknown-linux-musl`, static, not PIE, `target-cpu=silvermont`. AVX, AVX2, FMA and BMI code only where the library asks the processor first.
- `serve` listens on `127.0.0.1:8791`. A request with an `Origin` header gets 403.
- Nothing is installed without a tap, or when the car is not surely parked. Unknown counts as driving.
- Looking by itself: ignition off, no phone connected, at most once in 20 hours.
- A package is used only if signature, size, checksum and paths are right. Wrong: deleted.
- No name of a network, no address and no password in the log. `/run/updater.log`, at most 64 KiB.
- Strict lints (`warnings`, `clippy::pedantic` denied), no underscore bindings. Comments stand alone.
- TDD without exception. 100 % lines, functions and regions for Rust, lines for shell. No exclusions.
- Every commit: conventional title, `Refs: #16`.

## Review Focus

1. **The car's clock is wrong after a flat 12 V battery,** so every certificate looks invalid. The page must say so, not "no network". (Task 4)
2. **The car is switched on in the middle of a download.** The hotspot must be back before the rest is tidied up. (Task 6)
3. **The hotspot was off before looking** (wired phone, or switched off by the owner). It must stay off afterwards. (Task 6)
4. **A network that needs a login page** answers every request with its own page. That must read as "no answer from GitHub". (Task 4)
5. **"Install" is tapped twice,** or while a stick is installing. One installation runs. (Task 7)

## Files

```
addons/
  .gitignore
  tools/check.sh  check-cpu.sh  package.sh   and tests/ for each
  updater/
    Cargo.toml Cargo.lock rust-toolchain.toml .cargo/config.toml
    keys/release.pub            the public half, base64 of 32 bytes
    src/main.rs lib.rs cli.rs
    src/version.rs              aio-v1.2.3, its order
    src/manifest.rs             the signed file
    src/package.rs              checks and unpacks the zip
    src/store.rs                what is kept in the car, and the state
    src/github.rs               Web trait, list and fetch
    src/car.rs real_car.rs      Car trait and the car itself
    src/look.rs                 when to look, and looking
    src/install.rs              starting payload.sh, and after the restart
    src/text.rs                 every sentence shown
    src/http.rs app.rs          loopback server, ties it together
    package/                    addon.conf, Updates.qml, icon.png, run.sh
    tests/                      binary.rs, run_sh.sh, tst_Updates.qml, whole_way.sh
.github/workflows/addons.yml
```

In the car: `/rw_data/ioniqapp/updates/` with `ready/`, `current/`, `before/` (zip, `update.json`, `update.json.sig` each), `work/` and `state.json`. Uninstalling IONIQ Tools removes it.

## The signed file

`<tag>-update.json`, and `<tag>-update.json.sig` with the 64 raw bytes of an Ed25519 signature over the exact file:

```json
{"format":1,"version":"aio-v1.3.0","zip":"aio-v1.3.0-USB-Install.zip","size":8123456,"sha256":"<64 hex>",
 "ioniq_tools":"v2.8.66","addiocable":"car-v1.2.104-1","notes":"..."}
```

The add-on's own folder holds `release.json` with `version`, `ioniq_tools` and `addiocable`: the version in the car.

---

### Task 1: A crate that builds for the car, and its checks

- [ ] `tools/tests/check-cpu.sh`, then `check-cpu.sh`: a fake `objdump` gives listings. Only SSE: 0. `ymm` in `<my_function>`: 1 and its name. In a symbol of the allowed libraries (`ring_core`, `memchr::arch`): 0. Empty listing: 1.
- [ ] `tests/binary.rs`, then `cli::run(args: &[String], out: &mut dyn Write) -> ExitCode`: `--version`; anything unknown prints the usage and exits 2.
- [ ] `check.sh`, the same locally and in CI: fmt, clippy, underscore search, `cargo llvm-cov` at 100, shell tests under `kcov` at 100, musl build, `readelf` says `EXEC`, `check-cpu.sh`, `qemu-x86_64 -cpu Westmere updater --version`.
- [ ] `addons.yml` runs it. Prove that an untested function and an untested shell branch make it fail.

### Task 2: Versions and the signed file

Produces: `Version::parse(&str) -> Option<Version>` (`Ord`, `Display`); `Manifest::verify(json: &[u8], signature: &[u8], key: &[u8; 32]) -> Result<Manifest, Refused>`.

- [ ] `aio-v1.10.0 > aio-v1.9.9`; `aio-test`, `v1.0.0`, `aio-v1.0`, `aio-v01.0.0` are none.
- [ ] One changed byte in the file, another key, 63 bytes of signature: `Refused::Signature`, before the JSON is read. Another `format`, a `zip` with `/` or `..`, a size above 64 MiB, a bad checksum text: `Refused::Content`.

### Task 3: The package, and what is kept

Produces: `package::check(zip: &Path, manifest: &Manifest)`, `package::unpack(zip: &Path, to: &Path)`, `Store` with `ready()`, `current()`, `put_ready(..)`, `promote()`, `state()`, `save(&State)`, `room() -> u64`.

- [ ] Wrong size, wrong checksum, no `payload.sh` at the top, `../x`, `/x`, a link, more than 2000 files, more than 200 MiB unpacked (counted while unpacking): refused, and nothing is left in `work/`.
- [ ] Room: unpacked size plus the zip plus 100 MiB must be free.
- [ ] Files are written to `.new`, synced and renamed. A damaged `state.json` counts as a new one. A leftover `.new` or `work/` is removed at the start.

### Task 4: GitHub

Produces: `trait Web { fn get(&self, url: &str, limit: u64, stop: &Stop, to: &mut dyn Write) -> Result<(), WebProblem>; }`, `newest(web, key) -> Result<Option<Found>, Problem>`, `Found { manifest, accepted: bool }`, `fetch(web, &Found, &Store, &Stop)`.

- [ ] Against a local server: newest by version and not by date; drafts, other tags and releases without the signed file are skipped; `accepted` is the absence of `prerelease`; only `https` of `github.com` and `githubusercontent.com` outside tests, for redirects too.
- [ ] Problems told apart: no network, GitHub gives no sensible answer (also a login page), too many requests, certificate not yet or no longer valid → "The car's clock may be wrong", stopped.
- [ ] More bytes than announced, a download that ends early, one that stands still for 20 s: an error, nothing kept.
- [ ] The package of the version in the car is fetched too, if it is not in `current/` and has a signed file.
- [ ] The request says `ioniq-updater` and nothing about the car.

### Task 5: The car

Produces: `trait Car { ignition() -> Option<bool>; parked() -> Option<bool>; phone_connected() -> bool; hotspot_on() -> bool; saved_networks() -> Vec<String>; join(&str) -> Result<(), CarProblem>; leave(); hotspot_back(); message(&str); installed() -> Installed; }`

| Need | Source |
|---|---|
| Ignition | `dbus-send --session`, `com.lge.hyundai.avn.appmanager /Information com.lge.avn.appmanager.info.ask_ign_status`; 0, 1, else unknown |
| Parked | No source yet: unknown. One place to add it when the logs show the signal |
| Phone | `wl -i <wl*> assoclist`, or `iw … station dump` if `wl` fails |
| Hotspot, networks, joining | `127.0.0.1:8787`: `/api/status`, `/api/wifi/saved`, `POST /api/wifi/connect` with `ssid` and `use_saved=1`, `/api/wifi/disconnect`, `/api/carplay/live-on` |
| Message | `ioniq-popup.sh`, arguments only, never through a shell |
| Installed | `release.json`, `bin/version.txt` of IONIQ Tools, `ADDIO_VERSION=` in `iap2_bridge.sh` |

- [ ] One test per row, with stand-in programs, folders and a local server. Missing, silent, slow and nonsense answers each have a test.
- [ ] Names of networks with quotes, `&`, `%`, emoji and spaces at the ends arrive unchanged.

### Task 6: Looking

Produces: `due(now, &State, ignition, phone) -> bool`; `look(car, web, store, stop, asked: bool) -> Outcome`.

- [ ] It looks once after the car was switched on and off again, never when a door only wakes the screen.
- [ ] `due`: every condition alone makes it false. A clock that jumped back does not block looking for more than one day.
- [ ] Already on a network: no joining, no leaving. Otherwise saved networks one by one, then `hotspot_back` if it was on, else `leave`. Also after an error and after a stop.
- [ ] Ignition on: a download stops within 2 s. Connecting to a network cannot be stopped, it takes up to half a minute. "Look now" is not stopped by the ignition.
- [ ] One message per version, at the next ignition on, only if it is newer than the one in the car.

### Task 7: Installing, and after the restart

Produces: `begin(store, car, which: Which) -> Result<(), Refused>` with `Which::{Ready, Before}`; `run_install(dir)`; `after_start(store, car) -> Option<Result_>`.

- [ ] Refused: not surely parked, nothing there, no room, one running: any process that runs a `payload.sh`, from a stick too.
- [ ] Everything is checked again, signature included, right before unpacking. `Before` is the only way to an older version.
- [ ] `install` runs from a copy in `/run`, in its own session, and survives the end of `serve`. It starts `/bin/sh <dir>/payload.sh <dir>` with the output in a log.
- [ ] `payload.sh` fails without a restart: the page shows it, and the add-on is started again.
- [ ] After the restart: both versions right → "Installed": the package moves to `current/`, and the one that was there to `before/`. Going back swaps them the other way. One is wrong → its name. Nothing changed → "was interrupted, install again". Never starts an installation.

### Task 8: The server, the page and the folder

- [ ] Routes: `GET /state`, `POST /look`, `/stop`, `/install`, `/back`, `/auto?on=0|1`. `Origin` → 403, wrong method 405, unknown 404, silent client dropped after 2 s.
- [ ] `run.sh`: a second `start` changes nothing; `stop` ends only our own process.
- [ ] The page, run for real against a stand-in server: each row of the design's table, notes as plain text, "Install" off when not parked and the reason next to it, no answer, no second request while one runs, day and night.
- [ ] `icon.png` 99x99, drawn by a script. `package.sh <id> <binary> <out>`: flat folder with `SHA256SUMS`.

### Task 9: Signing and the zip

- [ ] `release.py manifest` writes the signed file's text, `zip_check.py` refuses a zip without the add-on or with another `release.json`. Tests first.
- [ ] The key: made once, straight into the secret `UPDATE_SIGNING_KEY` of the environment `release`, which only `main` may use. Never on disk, never shown. The public half is committed.
- [ ] `zip.yml` builds the add-on into the zip. The release job signs, checks the signature against the committed half, and publishes both files. `dependabot.yml` is theirs: our crates are checked by `cargo deny` in `check.sh`.

### Task 10: The whole way

- [ ] `tests/whole_way.sh` in a container with the car's BusyBox: stand-in for GitHub, a signed zip from this branch, look, fetch, install up to the start of `payload.sh`, a stand-in restart, the result, and back.
- [ ] The real GitHub, once by hand, with the musl binary.
- [ ] A review of the whole branch, `addons/README.md`, then the pull request. It removes this plan. Card to "Waiting": the owner, at the car.
