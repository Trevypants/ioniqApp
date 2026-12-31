# Phone Switch Implementation Plan

Issue: #10

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Switch the car's screen between an Android Auto phone and a CarPlay phone with two presses of the console ★ or one tap on a Home tile, delivered in one all-in-one USB zip.

**Architecture:** One static Rust binary, `phone-switch`, with two commands: `serve` (holds all rules, answers on loopback HTTP) and `press` (called by `star.sh`, prints one line). The rules are pure modules; everything that touches the car sits behind the `Car` trait. The QML page and shell scripts contain no rules.

**Tech Stack:** Rust 2024 (toolchain 1.100.1), zbus 6.5 on a tokio current-thread runtime, serde_json, QtQuick 2.4 with ES5, POSIX sh, GitHub Actions.

**Spec:** `addons/phone-switch/docs/design.md`

## Global Constraints

- New files only: everything under `addons/`, plus `.github/workflows/addons.yml` and the board's own files. No upstream file is edited.
- Every commit names its card: `Refs: #6` for tasks 1 to 4, `#7` for 5 and 6, `#8` for 7, `#9` for 8, `#10` for 9.
- Target `x86_64-unknown-linux-musl`, static, **not** PIE, `target-cpu=silvermont`. No AVX, AVX2, FMA or BMI code may run.
- QML is ES5 only. The shipped add-on folder is flat, with LF line endings.
- `serve` listens on `127.0.0.1:8790` only. Ports 8787, 8788 and 7099 belong to others.
- Second press counts within 8 s; presses less than 0.5 s apart count as one; a switch gets 45 s; `ui_switch` must appear within 5 s; `press` exits within 2 s.
- Never start a switch without a confirmed press or a tap. Never switch back.
- Logs: shortened addresses (`…:EE:01`), never names, at most 64 KiB in `/run/phone-switch.log`.
- Clippy with `-D warnings`. No underscore bindings: no `let _ =`, `use X as _`, `_name` variables, parameters or fields.
- Comments, docstrings and test names stand alone: no reference to a plan, task or ticket.
- **TDD, without exception:** write the test, run it and see it fail for the expected reason, write the least code that passes, run it again, then tidy up. No production line is written before a failing test asks for it. Reviewers check this in the commit history: each commit holds the tests together with the code they asked for.
- **100 % coverage, without exclusions:** lines, functions and regions for all Rust code, lines for all shell scripts. No ignored files, no `coverage(off)`, no skip markers. Code that cannot be reached is deleted, not excused.
- QML has no coverage tool. It holds no rules, and every state and action it has gets a test that runs the real page.
- Nothing personal in the repository: no real addresses, phone names, logs, Wi-Fi passwords or Hyundai files.
- Licence GPL-3.0-or-later. Release tags start with `aio-`, because a tag starting with `v` starts the original project's release workflow.

## Review Focus

1. **The other phone takes the screen by itself between the two presses.** The second press must say it is already on screen and must not end that session. (Task 4)
2. **Bluetooth answers slowly.** `press` has already given up, so the driver saw no question. That press must not count as the first of two. (Task 4)
3. **addioCable restarts during a switch**, so its progress file starts again and is shorter than before. The new lines must still be read. (Task 3)
4. **Phone names with quotes, line breaks, emoji or 100 characters.** The ★ message, JSON and pop-up must stay intact. (Task 2)
5. **`run.sh start` runs twice**, as it can after an update. There must be one `serve`, and the second must exit quietly. (Task 7)

## Gate before Task 1: car checks

The owner does these parked. **Do not start Task 1 until checks 1 and 3 pass.**

1. Switch both ways with the existing projection icon, three times each. Note the time and any failure.
2. After a switch, make a call. Note which phone it uses.
3. Put `car-test/star.sh` on an empty stick, plug it in, set console ★ to `Script`. Press ★ on Home, in CarPlay and in Android Auto. Note whether the message is readable each time.
4. Note what Hyundai's own ★ action does at the same moment.

If 1 fails, stop. If 3 fails, return to the design. If a switch regularly takes longer than 35 s, raise the 45 s limit in the design first.

## Files

```
addons/
  .gitignore                    allow PNG; ignore target/, dist/, *.log, star.recent, VarUpgrade, *.env
  tools/check.sh                every check, the same locally and in CI
  tools/check-cpu.sh            refuse forbidden instructions in a binary
  tools/package.sh              build one flat add-on folder with SHA256SUMS
  tools/make-aio.sh             official zip + add-ons -> one zip
  tools/tests/*.sh              tests for these scripts
  phone-switch/
    Cargo.toml Cargo.lock rust-toolchain.toml .cargo/config.toml
    src/main.rs                 one call to cli::run
    src/lib.rs                  module list
    src/cli.rs                  the commands: serve, press, --version
    src/phone.rs                Addr, PhoneType, Phone, names
    src/choice.rs               who is on screen, who is next
    src/star.rs                 press timing
    src/progress.rs             following a switch
    src/text.rs                 every sentence shown to the driver
    src/car.rs                  Car trait, Problem, FakeCar for tests
    src/app.rs                  ties the rules to a Car
    src/http.rs                 small loopback server and client
    src/real_car.rs             Car on the head unit: files, HTTP, pop-up
    src/bluetooth.rs            D-Bus calls only
    package/                    addon.conf, PhoneSwitch.qml, icon.png, run.sh, star.sh
    gen_icon.py                 draws package/icon.png
    tests/binary.rs             runs the finished program
    tests/bluetooth.rs          runs against a real D-Bus daemon with a stand-in car service
    tests/tst_PhoneSwitch.qml   runs the real page against a stand-in server
    tests/run_sh.sh             tests for run.sh and star.sh
.github/workflows/addons.yml
```

---

### Task 1: Crate that builds for the car

**Files:** Create `addons/.gitignore`, `addons/phone-switch/{Cargo.toml,Cargo.lock,rust-toolchain.toml,.cargo/config.toml,src/main.rs,src/lib.rs,src/cli.rs,tests/binary.rs}`, `addons/tools/{check.sh,check-cpu.sh}`, `addons/tools/tests/check-cpu.sh`, `.github/workflows/addons.yml`

**Interfaces:**
- Produces: `pub fn run(args: &[String], paths: &Paths, out: &mut dyn Write) -> ExitCode` in `cli.rs`, with an empty `pub struct Paths` that Task 6 fills; `phone-switch --version` prints `phone-switch <version>`; `check-cpu.sh <unstripped-elf>` exits 0 or 1; `check.sh`; CI job `check`.

- [ ] **Step 1: Write `addons/tools/tests/check-cpu.sh`.** It puts a fake `objdump` first in `PATH` that prints a fixed listing, and asserts: only SSE → exit 0; `vpbroadcastb ymm0` in `<my_function>` → exit 1 and the function name in the output; the same instruction in a symbol containing `memchr::arch::x86_64::avx2` → exit 0; `tzcnt` in `<my_function>` → exit 1; empty listing → exit 1.
- [ ] **Step 2: Run it.** `sh addons/tools/tests/check-cpu.sh`. Expected: fails, script missing.
- [ ] **Step 3: Write `check-cpu.sh`** (`objdump -d -C --no-show-raw-insn`). Forbidden: any `ymm`/`zmm` register, any mnemonic starting with `v` except `verr`, `verw`, `vmcall`, and `andn bextr blsi blsmsk blsr tzcnt bzhi mulx pdep pext rorx sarx shlx shrx adcx adox`. The one allowed symbol is the `memchr` AVX2 module, which that library only calls after asking the CPU. Run the test again. Expected: `ALL PASS`.
- [ ] **Step 4: Create the crate with a failing test.** `tests/binary.rs` runs `env!("CARGO_BIN_EXE_phone-switch")`: `--version` prints `phone-switch 0.1.0` and exits 0; no argument or an unknown one prints `usage: phone-switch serve | press | --version` and exits 2. Run it and see it fail, then write `cli::run`. `main.rs` only calls it. Edition 2024, `license = "GPL-3.0-or-later"`, `publish = false`, release profile `opt-level="s"`, `lto=true`, `codegen-units=1`, `panic="abort"`. Dependencies: `zbus = { version = "6.5", default-features = false, features = ["tokio","proxy"] }`, `tokio` with `rt,time`, `serde` with `derive`, `serde_json`. Development only: `zbus` with `service`, `tempfile`. Lints: `warnings = "deny"`, `clippy::pedantic = "deny"`, `clippy::let_underscore_untyped = "deny"`, `clippy::let_underscore_must_use = "deny"`. `.cargo/config.toml`, for the musl target only:

```toml
[target.x86_64-unknown-linux-musl]
rustflags = ["-Ctarget-cpu=silvermont", "-Crelocation-model=static", "-Ctarget-feature=+crt-static"]
```

- [ ] **Step 5: Write the workflow.** Triggers: `push` and `pull_request` with paths `addons/**` and the workflow itself. `permissions: contents: read`. Actions pinned to the same commits as `ci.yml`. Job `check` on `ubuntu-latest` installs the tools and runs `addons/tools/check.sh`, which does: `cargo fmt --check`; `cargo clippy --locked --all-targets`; a grep that fails on `let _\b`, `as _\b` and `\b_[a-z]\w*\s*:` in `src/`; `cargo llvm-cov --locked --all-targets --fail-under-lines 100 --fail-under-functions 100 --fail-under-regions 100`; every `addons/**/tests/*.sh` under `kcov` (image `kcov/kcov`, pinned by digest), failing below 100 % for the scripts in `addons/`; release build for musl; `readelf -h` shows `EXEC`; `check-cpu.sh`; `qemu-x86_64 -cpu Westmere phone-switch --version`.
- [ ] **Step 6: Prove the coverage check works.** Add an unused function on a scratch commit, run `check.sh`, see it fail, and remove it. Do the same with an untested `if` in `check-cpu.sh`. On a Mac, run `check.sh` in a Linux container, because D-Bus, `kcov` and `/proc` are not there.
- [ ] **Step 7: Push the branch and check the run.** `gh run watch --exit-status`. Expected: success. If Actions are still off for the fork, the owner opens `https://github.com/Trevypants/ioniqApp/actions` and clicks the enable button once.
- [ ] **Step 8: Commit** `Build the phone switch program for the car's processor`.

### Task 2: Phones, names and choosing the next one

**Files:** Create `src/phone.rs`, `src/choice.rs`

**Interfaces:**
- Produces:

```rust
pub struct Addr(/* private */);               // "AA:BB:CC:DD:EE:01"; Ord, Hash, Clone
impl Addr { pub fn parse(text: &str) -> Option<Self>; pub fn short(&self) -> String; }
pub enum PhoneType { CarPlay, AndroidAuto }   // label(): "CarPlay" / "Android Auto"; from_tag("ios"|"android")
pub struct Phone { pub addr: Addr, pub name: Option<String>, pub kind: PhoneType, pub connected: bool }
pub fn clean_name(raw: &str) -> Option<String>;
pub fn display_name(phone: &Phone, all: &[Phone]) -> String;
pub struct Signals { pub android_active: bool, pub carplay_addr: Option<Addr> }
pub enum OnScreen { Nobody, Known(Addr), Unknown }
pub fn on_screen(phones: &[Phone], signals: &Signals) -> OnScreen;
pub enum Next { Phone(Addr), OnlyOnePhone, NoPhones, AskOnTile }
pub fn next_phone(phones: &[Phone], on_screen: &OnScreen, recent: &[Addr]) -> Next;
```

- [ ] **Step 1: Write the failing tests for `phone.rs`:**

```rust
assert_eq!(Addr::parse("/x/dev_aa_bb_cc_dd_ee_01/s0").unwrap().to_string(), "AA:BB:CC:DD:EE:01");
assert_eq!(Addr::parse("aa-bb-cc-dd-ee-01"), Addr::parse("AA:BB:CC:DD:EE:01"));
assert_eq!(Addr::parse("AA:BB:CC:DD:EE"), None);
assert_eq!(Addr::parse("AA:BB:CC:DD:EE:01").unwrap().short(), "…:EE:01");
assert_eq!(clean_name("  Sam's\n\"iPhone\" 🚗 "), Some("Sam's \"iPhone\" 🚗".into()));
assert_eq!(clean_name(&"é".repeat(100)).unwrap().chars().count(), 40);
assert_eq!(clean_name("\u{0}\n "), None);
// no name: "iPhone" / "Android phone"; two unnamed iPhones: "iPhone EE01" / "iPhone EE02"
// two phones with the same name get the same four characters added
```

- [ ] **Step 2: Write the failing tests for `choice.rs`,** one per rule: Android active and one Android paired → `Known`; two Androids, one connected → that one; two connected → `Unknown`; CarPlay address of a paired phone → `Known`; of an unpaired phone → `Unknown`; both signals → Android wins; nothing → `Nobody`. For `next_phone`: the phone on screen is never returned; connected before unconnected; then `recent` order (newest first); then address; `Unknown` → `AskOnTile`; one phone that is on screen → `OnlyOnePhone`; one phone and `Nobody` → that phone; empty → `NoPhones`.
- [ ] **Step 3: Run** `cargo test --locked`. Expected: does not compile.
- [ ] **Step 4: Implement both files.** `clean_name` turns runs of whitespace and control characters into one space, trims, then keeps 40 characters.
- [ ] **Step 5: Run** `cargo test --locked`. Expected: pass.
- [ ] **Step 6: Commit** `Choose which phone the star button offers next`.

### Task 3: Press timing and following a switch

**Files:** Create `src/star.rs`, `src/progress.rs`

**Interfaces:**
- Consumes: `Addr`, `PhoneType`.
- Produces (times are `Duration` since the program started):

```rust
pub enum Press { First, Confirm(Addr), Bounce }
pub struct Star { /* armed: Option<(Addr, Duration)> */ }
impl Star { pub fn press(&mut self, now: Duration) -> Press; pub fn arm(&mut self, target: Addr, now: Duration); pub fn clear(&mut self); }

pub struct Target { pub addr: Addr, pub kind: PhoneType, pub only_one_of_kind: bool }
pub enum Outcome { Ready, ReadyUnnamed, OtherPhoneBack, NotConnected, NoResponse }
pub struct Follow { /* private */ }
impl Follow {
    pub fn new(target: Target, started: Duration) -> Self;
    pub fn step(&mut self, new_lines: &str, signals: &Signals, now: Duration) -> Option<Outcome>;
}
pub fn new_text(file: &str, seen: usize) -> (&str, usize);
```

- [ ] **Step 1: Write the failing `star.rs` tests:** press → `First`; armed at 10.0 s: 10.4 s → `Bounce`, 10.5 s → `Confirm`, 18.0 s → `Confirm`, 18.1 s → `First`; `Confirm` disarms, so the next press is `First`; a bounce does not extend the 8 s; `clear` → `First`.
- [ ] **Step 2: Write the failing `progress.rs` tests:**
  - No `ui_switch`: `None` at 4.9 s, `NoResponse` at 5.0 s. Lines before `ui_switch` never count as success.
  - CarPlay target: `ui_switch`, `tunnel_start`, address equals target → `Ready`. Another iPhone's address → `OtherPhoneBack`. No address yet → `None`, and `ReadyUnnamed` at 45 s.
  - CarPlay target and a new `aa_projection_active` → `OtherPhoneBack`.
  - Android target and `aa_projection_active` with `android_active` → `Ready` if `only_one_of_kind`, else `ReadyUnnamed`. `tunnel_start` → `OtherPhoneBack`.
  - `tunnel_start` followed by `tunnel_end` before success → keeps waiting. Nothing by 45 s → `NotConnected`.
  - A half-written last line is kept until the rest arrives.
  - `new_text("abcdef", 4)` is `("ef", 6)`; `new_text("ab", 4)`, a restarted file, is `("ab", 2)`; a position inside a multi-byte character does not panic.
- [ ] **Step 3: Run** `cargo test --locked`. Expected: does not compile.
- [ ] **Step 4: Implement.** A line is `<seconds> <stage>`; ignore anything else.
- [ ] **Step 5: Run again.** Expected: pass. **Commit** `Time the star presses and follow a switch to its result`.

### Task 4: The app: presses, taps and the phone list

**Files:** Create `src/car.rs`, `src/text.rs`, `src/app.rs`

**Interfaces:**
- Consumes: everything from Tasks 2 and 3.
- Produces:

```rust
pub enum Problem { BluetoothSilent, BridgeOff, ModeNotBoth }
pub enum StarSetup { Ready, NotScript, OtherScript }
pub struct Device { pub addr: Addr, pub name: Option<String>, pub connected: bool }
pub trait Car: Send + Sync {
    fn now(&self) -> Duration;
    fn sleep(&self, time: Duration);
    fn devices(&self) -> Result<Vec<Device>, Problem>;
    fn phone_type(&self, addr: &Addr) -> Result<Option<PhoneType>, Problem>;
    fn mode_is_both(&self) -> bool;
    fn signals(&self) -> Signals;
    fn request_switch(&self, addr: &Addr) -> Result<(), Problem>;
    fn progress_file(&self) -> String;
    fn app_on_screen(&self) -> Option<i32>;
    fn bring_to_front(&self);
    fn popup(&self, text: &str);
    fn recent(&self) -> Vec<Addr>;
    fn save_recent(&self, recent: &[Addr]);
    fn star_setup(&self) -> StarSetup;
}
pub struct Job { /* target, name, position in the progress file */ }
pub struct Reply { pub text: String, pub job: Option<Job> }
pub struct App<C: Car> { /* car, Mutex<State> */ }
impl<C: Car> App<C> {
    pub fn new(car: C) -> Self;
    pub fn press(&self) -> Reply;
    pub fn tap(&self, addr: &Addr) -> Reply;
    pub fn overview(&self) -> Overview;   // serde::Serialize
    pub fn follow(&self, job: Job);       // blocks until the outcome, polls every 250 ms
}
```

`Overview` as JSON: `{"phones":[{"addr","name","type":"CarPlay"|"Android Auto","connected":bool,"on_screen":bool}],"switching":string|null,"star":"ready"|"not_script"|"other_script","problem":string|null}`.

Exact sentences in `text.rs`:

| Case | Text |
|---|---|
| First press | `Press ★ again for {name} ({type})` |
| First press, not connected | `{name} is not connected yet. Press ★ again to try. This ends {current type}.` (last sentence only if a phone is on screen) |
| Started | `Switching to {name}…` |
| Already switching | `Still switching to {name}…` |
| Already on screen | `{name} is already on screen.` |
| Ready, other app showing | `{name} is ready.` |
| Ready, unnamed | `{type} is ready.` |
| Other phone back | `{name} did not connect. {other name} is back on screen.` (`Another phone` if unknown) |
| Not connected | `{name} did not connect. Press ★ twice to try again.` |
| No response, bridge off | `addioCable did not respond.` / `addioCable is not running.` |
| Mode | `Set wireless mode to Both in IONIQ Tools.` |
| Bluetooth silent | `Bluetooth did not answer. Try again.` |
| No phones, one phone | `No phone is paired.` / `No second phone is paired.` |
| Unknown | `Choose a phone on the Phone switch tile.` |
| Not paired any more | `That phone is no longer paired.` |

- [ ] **Step 1: Write `FakeCar`** (`#[cfg(test)]`, in `car.rs`): settable answers, a clock that `sleep` and a settable `devices()` delay move forward, and lists of recorded calls.
- [ ] **Step 2: Write the failing tests:**
  - One press: text as above and **no** switch request. Two presses 2 s apart: one request, for the right address, and a job.
  - Second press 0.3 s later: same text as the first, no request.
  - Second press when the target is already on screen: `is already on screen`, no request.
  - `devices()` takes 1.3 s: `Bluetooth did not answer. Try again.`, and the next press is a first press. The limit is 1.2 s from the start of `press`.
  - Target unpaired between presses, and a tap on an unpaired address: `no longer paired`, no request.
  - A press or tap while switching: `Still switching`, no second request. After `follow` ends, presses work again, for every outcome.
  - `tap` starts at once. A tap on the phone on screen: `is already on screen`.
  - Phones with an unknown type are left out. Each `Problem` gives its sentence in `press`, `tap` and `overview`.
  - `follow`, `Ready`: app 11, 110 or 111 on screen → `bring_to_front`, no pop-up. App 5 or `None` → pop-up `is ready`, no `bring_to_front`.
  - `follow`, every other outcome: exact pop-up text, `bring_to_front` never called.
  - `recent`: a success or a newly seen phone on screen moves to the front; saved only when the order changes; at most 8 kept.
  - The exact JSON of an overview with two phones.
- [ ] **Step 3: Run** `cargo test --locked`. Expected: does not compile.
- [ ] **Step 4: Implement.** Order of checks in `press` and `tap`: already switching, wireless mode, phone list, rules. Read the progress file's length before sending the request. Do not hold the lock while waiting for the car.
- [ ] **Step 5: Run again.** Expected: pass. **Commit** `Switch phones on a confirmed press or a tap`.

### Task 5: Loopback server and `press`

**Files:** Create `src/http.rs`; modify `src/cli.rs`

**Interfaces:**
- Consumes: `App`, `Reply`, `Overview`.
- Produces: `pub fn serve<C: Car + 'static>(app: Arc<App<C>>, listener: TcpListener) -> io::Result<()>`; `pub fn request(port: u16, method: &str, path: &str, limit: Duration) -> io::Result<String>` (returns the body); routes `GET /phones` → JSON, `POST /press` → plain text, `POST /switch?addr=<MAC>` → `{"text":string}`.

- [ ] **Step 1: Write the failing tests,** against a real listener on port 0 with `FakeCar`: the three routes; `Origin` header in any letter case → 403 and nothing happens; unknown path → 404; wrong method → 405; bad address → 400; more than 4096 bytes → 400; a client that sends nothing is dropped after 2 s and does not hold up another client; `request` to a closed port gives an error; `request` to a server that never answers returns within its limit.
- [ ] **Step 2: Run.** Expected: does not compile.
- [ ] **Step 3: Implement** with `std::net`, one thread per connection, at most 8 at once (then 503). `Connection: close` on every answer. A `Job` runs in its own thread after the answer is sent.
- [ ] **Step 4: Write the failing `cli.rs` tests,** calling `run` with ports and the pid file from `Paths`: `press` with a stand-in server prints `RESULT: <its text>`; with nothing listening, and with a server that never answers, it prints the `not running` line in under 2 s; `serve` on a taken port exits 0 and writes no pid file; `serve` on a free port writes its pid and answers `/phones`. Run them and see them fail.
- [ ] **Step 5: Implement `press` and `serve` in `cli.rs`.** `press`: `request(8790, "POST", "/press", 1500 ms)`, print `RESULT: {text}`, exit 0. On any error print `RESULT: Phone switch is not running. Restart the screen.`, exit 0. `serve`: a taken port means another copy runs, so exit 0; otherwise write `/run/phone-switch.pid`.
- [ ] **Step 6: Run** `cargo test --locked`, then `cargo run -- press` with nothing running. Expected: pass, and the `not running` line in under 2 s. **Commit** `Serve the phone list and star presses on loopback`.

### Task 6: The real car

**Files:** Create `src/real_car.rs`, `src/bluetooth.rs`, `tests/bluetooth.rs`; modify `src/cli.rs`

**Interfaces:**
- Produces: `RealCar::new(paths: Paths) -> Self`, where every path, port and the pop-up script are fields of `Paths`, so tests can point them at temporary folders and local servers.

| Need | Source |
|---|---|
| Mode | first `mode=` in `/rw_data/om/iap2/mode.conf`, else `/run/iap2bt/mode`; `aa`, `android*`, `carplay`, `cp` are not Both, all else is |
| Progress | `/run/iap2bt/state` |
| Android active | `/run/iap2bt/aa.active` exists **and** a state `01` row with local port `14A8` in `/proc/net/tcp` or `tcp6` |
| CarPlay phone | `/run/iap2bt/cp.vbtd_proj_mac` |
| Type, switch | `GET 127.0.0.1:7099/proto?addr=`, `/switch?addr=`, with `:` as `%3A`; refused connection → `BridgeOff` |
| Front | `POST 127.0.0.1:8787/api/carplay/front` with an empty body |
| Pop-up | `/bin/sh /rw_data/ioniqapp/bin/ioniq-popup.sh "Phone switch" <text> 6000`, passed as arguments, never through a shell string |
| Recent | `/rw_data/ioniqapp/phone-switch.recent`, one address per line, written to `.new` and renamed |
| ★ setup | `starkey_mode` is `script`, and line 2 of `/rw_data/ioniqapp/star.sh` is `# phone-switch add-on` |

- [ ] **Step 1: Write the failing tests for `real_car.rs`,** one per row above, using temporary folders, a fake pop-up script that records its arguments, and a local listener that records requests. Include missing files, CRLF, an empty recent file and one with rubbish lines. Log tests: no name in the log, addresses shortened, file restarts at 64 KiB.
- [ ] **Step 2: Run.** Expected: does not compile. **Implement `real_car.rs`.** Run again. Expected: pass.
- [ ] **Step 3: Write the failing tests in `tests/bluetooth.rs`.** Each starts its own `dbus-daemon --session --nofork --print-address` and a stand-in `vbtd` and app manager built with `zbus`. The process folder is a parameter, so a temporary one can name the test's own process `vbtd-51`. Assert:
  - two phones come back with address, name and connected state; `getPairedAttribute` false is left out; objects without `ConnectSPP` are left out
  - no `getNameAttribute` → the alias; neither → no name; no `getAddressAttribute` → the address from the object path
  - the stand-in counts its calls: the skipped media and service children are never asked
  - `BluetoothSilent` for: no environment file, a file without the address line, no daemon, no `vbtd` process, `vbtd` not on the bus, a reply that never comes (within 1.1 s in total), a reply of the wrong type
  - `app_on_screen` returns the number, sends `1i32`, and gives `None` when the service is missing, silent or answers with text
  - the XML scan: both quote styles, nested nodes, absolute child names ignored, broken XML gives an empty result
- [ ] **Step 4: Run.** Expected: does not compile. **Implement `bluetooth.rs`:** `pub fn devices(env_file: &Path, proc_dir: &Path) -> Result<Vec<Device>, Problem>` and `pub fn app_on_screen(env_file: &Path) -> Option<i32>`. Address from `DBUS_SESSION_BUS_ADDRESS=` in `/tmp/session_appmgr.env`. Connect per call, 500 ms per D-Bus call, 1.1 s in total. Find `vbtd` by process name, then only its `:1.N` names, then introspect. `app_on_screen`: destination `com.lge.hyundai.avn.appmanager`, path `/Information`, interface `com.lge.avn.appmanager.info`, method `ask_drawing_application`. Adapt from the bridge's `vbtd.rs` and credit it at the top of the file. Run again. Expected: pass.
- [ ] **Step 5: Compare the stand-in services with the real ones.** The tests prove our code matches the stand-ins, not that the stand-ins match the car. Check every name, path and type against the bridge's `vbtd.rs` and `backend/ioniq-autoproj.sh`, and write the comparison in the commit message.
- [ ] **Step 6: Run `addons/tools/check.sh`.** Expected: pass, 100 % everywhere. **Commit** `Read phones and screen state from the car`.

### Task 7: The add-on folder

**Files:** Create `package/{addon.conf,PhoneSwitch.qml,icon.png,run.sh,star.sh}`, `tests/run_sh.sh`, `tests/tst_PhoneSwitch.qml`, `gen_icon.py`, `addons/tools/package.sh`, `addons/tools/tests/package.sh`

**Interfaces:**
- Produces: `package.sh <id> <binary> <out-dir>` creates `<out-dir>/<id>/`, flat, with `SHA256SUMS`.

`addon.conf`: `NAME=Phone switch`, `PAGE=PhoneSwitch.qml`, `ICON=icon.png` (99x99).

`star.sh`, exactly:

```sh
#!/bin/sh
# phone-switch add-on
BIN=${IONIQAPP_BASE:-/rw_data/ioniqapp}/addons/phone-switch/phone-switch
if [ ! -x "$BIN" ]; then
    rm -f "${IONIQAPP_BASE:-/rw_data/ioniqapp}/star.sh"
    echo "RESULT: Phone switch was removed. This button does nothing now."
    exit 0
fi
exec "$BIN" press
```

- [ ] **Step 1: Write `tests/run_sh.sh`** with a temporary `IONIQAPP_BASE`, `PHONE_SWITCH_RUN` instead of `/run`, and a fake binary that sleeps. Assert: `start` returns within 1 s and leaves one process; a second `start` leaves one process; `start` installs `star.sh`; an existing `star.sh` without our second line is never changed or removed; an older one of ours is replaced; `stop` ends the process and removes only our `star.sh`; `stop` with a stale pid file that belongs to another program does not end that program; `star.sh` without the add-on folder deletes itself and prints its `RESULT:` line; `car-test/star.sh` prints exactly one `RESULT:` line.
- [ ] **Step 2: Run** `sh addons/phone-switch/tests/run_sh.sh`. Expected: fails. **Write `run.sh` and `star.sh`.** Start with `setsid "$BIN" serve </dev/null >/dev/null 2>&1 &`; check `/proc/<pid>/cmdline` before ending a process (skip that check where `/proc` is missing, for tests on macOS); label `star.sh` with `chsmack -a '_'` if available. Run again. Expected: `ALL PASS`.
- [ ] **Step 3: Write the failing page tests** in `tests/tst_PhoneSwitch.qml`, run with Qt 5 `qmltestrunner -platform offscreen` against a small stand-in server that `check.sh` starts. The page has `property string server: "http://127.0.0.1:8790"` for this. Assert: two cards with name, type, `On screen` and `Tap to switch`; a tap sends one `POST` with the right address and shows the answer; a tap on the phone on screen is sent too and shows the answer; the problem text; the three ★ lines; three phones scroll; no answer shows the `not running` text and recovers when the server is back; a slow answer never causes a second request at once; a name with `<b>` appears as typed; day and night colours; the X emits `closeRequested()`. Run and see them fail.
- [ ] **Step 4: Write `PhoneSwitch.qml`,** laid out as in the design. `signal closeRequested()`. `GET /phones` on opening and every 2 s while visible, never two at once, with a 3 s limit. A tap sends `POST /switch?addr=` and shows the returned text. More than two phones: the row scrolls. No answer: `Phone switch is not running. Restart the screen.` ★ line: `Console star button: ready` / `set it to Script in IONIQ Tools` / `another star.sh is installed`. Day and night colours from `AppHomeModel.dayLightSuffix === "#GUI_DAY"`, guarded with `typeof`. Text elements use `textFormat: Text.PlainText`, so a phone name is never read as markup.
- [ ] **Step 5: Draw `icon.png`** with `gen_icon.py`, in the style of `ui/gen_icon.py`. Test first: the file is a 99x99 PNG with transparency, and running the script again gives the same picture.
- [ ] **Step 6: Write `addons/tools/tests/package.sh`, then `package.sh`.** Assert: only the five package files, the binary and `SHA256SUMS`; `sha256sum -c` passes; no CR in text files; a subfolder, a missing `PAGE` file or an id with a space makes it exit 1.
- [ ] **Step 7: Add to `check.sh`:** the page tests; `qmllint`; the ES5 check by copying `scripts/check_qml.py` and our QML into a temporary folder laid out as `scripts/` and `ui/`; `shellcheck -S error`; the shell tests with the car's BusyBox through `scripts/test-busybox.sh`; `package.sh`, then the original `tests/qmlpatch-addons.sh` still passes.
- [ ] **Step 8: Run everything, push, watch the run.** Expected: success. **Commit** `Package the phone switch as an add-on`.

### Task 8: One zip for the USB stick

**Files:** Create `addons/tools/make-aio.sh`, `addons/tools/tests/make-aio.sh`, `addons/README.md`; modify `.github/workflows/addons.yml`

**Interfaces:**
- Consumes: `package.sh`.
- Produces: `make-aio.sh <official.zip> <SHA256SUMS.txt> <packaged-addons-dir> <out.zip>`.

- [ ] **Step 1: Write the failing test** with a small made-up official zip. Assert: the result holds every official file byte for byte plus `ioniqapp/addons/<id>/`; exit 1 and no output file for a wrong checksum, a checksum list without the zip's name, an `ioniqapp/payload.sh` without `ioniqapp/addons/`, five add-ons, an add-on with a wrong `SHA256SUMS`, a wrong checksum inside the official zip, or a path in the zip that contains `..` or starts with `/`.
- [ ] **Step 2: Run.** Expected: fails. **Implement.** Run again. Expected: `ALL PASS`.
- [ ] **Step 3: Add job `aio`:** `workflow_dispatch` only, input `version` (empty = newest stable addioCable release), needs `check`, `permissions: contents: write` on this job only. Pass the input through `env`, and accept only `^v[0-9]+\.[0-9]+\.[0-9]+(-beta[0-9]+)?$`. Download with `gh release download -R LocalPaperAI/addioCable-HyundaiCarplay`. Publish as release `aio-<official version>-<run number>` with `IONIQ-AIO-with-addons.zip` and its checksum. The notes name the official version, its IONIQ Tools version and each add-on version, and say the package is unofficial.
- [ ] **Step 4: Write `addons/README.md`:** install, update, set ★ to `Script`, remove, and how to make a new zip. Say that ERIS needs only `payload.sh` on the stick.
- [ ] **Step 5: Run `make-aio.sh` on the real official zip** and compare its file list with the original. Expected: only `ioniqapp/addons/` is new.
- [ ] **Step 6: Commit** `Build one USB zip with addioCable, IONIQ Tools and the add-ons`.
- [ ] **Step 7: Ask the owner before merging to the fork's `main`.** The button to run a workflow only appears once it is there. After the merge, run `gh workflow run addons.yml` and check the release.

### Task 9: In the car

The owner does this parked, with the zip on an otherwise empty stick.

- [ ] The zip installs. The tile and icon appear. Set console ★ to `Script`; the tile says `ready`.
- [ ] Phone names on the tile are right. If they are `iPhone` and `Android phone`, the car gives no names; note it.
- [ ] One press changes nothing. Two presses switch, in both directions, three times each.
- [ ] A second message replaces the first and does not wait behind it.
- [ ] With the friend's phone switched off: the warning, then the right result.
- [ ] Switch, then select reverse with the brake held: the camera stays.
- [ ] Restart the car: ★ still works, and Home opens as fast as before.
- [ ] Delete only the add-on's folder in the Terminal app and restart: the next ★ press removes `star.sh`.
- [ ] Record the results in `addons/README.md`, without names or addresses.
