# Phone switch: design

Status: approved by the owner on 2026-12-27. The add-on is built after the parked car checks below.

"Owner" = the person who asked for this. "My call" = a choice made while writing, open to change.

## Intent

The owner drives with an Android phone (Android Auto). When a friend takes the wheel, the friend uses an iPhone
(CarPlay). Whoever drives should get their own phone on the screen without digging through menus. Today that takes
Settings → Device Connections → Phone Connection → projection icon.

## Goals

- Two presses of the console ★ button switch projection to the other phone.
- The driver always sees which phone they are about to switch to, and whether the switch worked.
- A Home tile lists the paired phones, shows which one is on screen, and switches with one tap.
- Written in Rust wherever the car allows it.
- One zip holds addioCable, IONIQ Tools and all of the owner's add-ons. Installing or updating means unzipping it onto an
  empty USB stick and plugging it in.

## Non-goals (first version)

- Automatic switching. With both phones in the car, Bluetooth cannot tell who is driving.
- Pairing or removing phones, or changing the wireless mode.
- Wired projection.
- A status-bar icon. Add-ons cannot add one.
- Any CAN traffic or vehicle control.

## Anti-goals

- A single accidental press must never interrupt navigation.
- The add-on must never slow down or break the Home screen or the boot.
- No changes to addioCable or IONIQ Tools code, so their updates can always be taken over without conflicts.

## Where it runs

- Car: Hyundai Ioniq 5 2022, Linux Gen5W head unit, rooted with ERIS, with the `IONIQ-AIO-USB-Install.zip` package.
- CPU: Intel Atom (Silvermont), x86-64, no AVX/AVX2/FMA/BMI. An illegal instruction kills the program.
- Old glibc (2.25), so the Rust program is a static musl binary.
- Qt 5.4: QML pages may only use ES5 JavaScript.
- Needs IONIQ Tools 2.8.0 or later (add-on support), addioCable running, and wireless mode `Both`.

## Existing pieces it builds on

Read from the source of both projects. Not yet tried in the owner's car.

| Piece | Fact |
|---|---|
| Add-on folder | `/rw_data/ioniqapp/addons/<id>/`, flat, with `addon.conf`, a QML page, a 99x99 icon, optional `run.sh start/stop`, `SHA256SUMS` |
| Switch request | `GET http://127.0.0.1:7099/switch?addr=<MAC>`. Always answers `OK`, even if the request is dropped. Only a new `ui_switch` line in the progress file shows that it started |
| Phone type | `GET http://127.0.0.1:7099/proto?addr=<MAC>` answers `ios` or `android` for known phones |
| Progress | `/run/iap2bt/state`, one appended line per step: `<seconds> <stage>`. `ui_switch` = switch started; `tunnel_start` = CarPlay up; `aa_projection_active` = Android Auto up |
| Android Auto active | `/run/iap2bt/aa.active` exists **and** there is a live TCP connection on port 5288. The file alone can be left over from a killed session |
| CarPlay phone | `/run/iap2bt/cp.vbtd_proj_mac` normally holds the address of the active CarPlay phone. There is no Android Auto equivalent |
| Reconnects | A switch first ends the current session. If the target has no Bluetooth connection, the other phones are disconnected too. After 30 seconds the bridge may connect any phone again |
| App on screen | `ask_drawing_application int32:1` on the session D-Bus: 11 = Home, 110 = CarPlay, 111 = Android Auto |
| Paired phones | Car's Bluetooth service `vbtd` on the session D-Bus (address in `/tmp/session_appmgr.env`). Phone objects have `ConnectSPP`, `getAddressAttribute`, `getConnectedAttribute` and probably `getNameAttribute` |
| ★ button | IONIQ Tools → console ★ → `Script` runs `/rw_data/ioniqapp/star.sh` as root and shows the last `RESULT:` line in a pop-up titled "star.sh - Finished" |
| Pop-up | `/rw_data/ioniqapp/bin/ioniq-popup.sh "<title>" "<text>" [ms]` |
| Bring to front | `POST http://127.0.0.1:8787/api/carplay/front` opens the active CarPlay or Android Auto screen. With no active session it starts a connection instead |
| Jailbreak | ERIS is installed in the car. When a stick is mounted it runs `payload.sh` from the top folder and writes `ERIS.log` there. It needs no other file on the stick |
| Add-on install | The official installer copies each `ioniqapp/addons/<id>/` that has an `addon.conf` and a matching `SHA256SUMS` |

## Approaches considered

1. **Console ★ button plus Home tile, as an add-on. Chosen by the owner.** No changes to their code, and one physical button from any
   screen. Costs: the console ★ is used up, and Hyundai's own ★ action still fires, because IONIQ Tools only listens.
2. **Icon in the top status bar.** Always visible, no button needed. Requires our own version of IONIQ Tools, which is
   updated very often, or acceptance by its author.
3. **Home tile only.** Simplest, but the owner wanted something easier to reach.

The owner chose the console ★ over the steering-wheel ★ because it is harder to press by accident.

## How it behaves

**First press** shows the target and changes nothing:
"Press ★ again for Friend's iPhone (CarPlay)".

**Second press within 8 seconds** starts the switch: "Switching to Friend's iPhone…". After 8 seconds, a press counts as
a first press again. Two presses less than 0.5 seconds apart count as one, so a bounce cannot confirm. (Both times: my
call.)

**If the target has no Bluetooth connection yet**, the first press says so: "Friend's iPhone is not connected yet. Press
★ again to try. This ends Android Auto." It warns but does not refuse, because the car may not connect a second phone by
itself. (My call.)

**Result.** One of these, within 45 seconds:

- The new phone is up. Its screen is brought to the front, but only if the car shows Home, CarPlay or Android Auto at
  that moment. Otherwise a pop-up says it is ready. The reverse camera, radio and other screens are never interrupted.
- The old phone came back, because addioCable reconnected it: "Friend's iPhone did not connect. My phone is back on
  screen."
- Nothing came up: "Friend's iPhone did not connect. Press ★ twice to try again."
- No `ui_switch` line within 5 seconds: "addioCable did not respond."

The add-on never starts a switch back itself, and does not stop addioCable from reconnecting the old phone. (My call.)

Success only counts for progress lines written after the request. CarPlay success also needs the phone's address in
`cp.vbtd_proj_mac`. For Android Auto only the type can be checked, so with two Android phones the message says "Android
Auto is ready" without a name.

**While a switch is running**, further presses only say that it is still switching.

**Which phone is "the other phone"?** Paired phones that addioCable recognises as CarPlay or Android Auto, minus the one
on screen. If several remain: connected phones first, then the most recently used, then by address. With nothing on
screen, the same order applies to all of them. The tile covers any other choice.

**Which phone is on screen?** For CarPlay, the address in `cp.vbtd_proj_mac`. For Android Auto, the paired Android
phone. If two Android phones are paired: the only connected one, else unknown. When unknown, the first press says "Choose a phone on the Phone switch tile".

**Problems it names in plain words:** no second phone paired, addioCable not running, wireless mode not `Both`, and
Bluetooth service not answering.

**Home tile:**

```
+----------------------------------------------+
|  Who's driving?                           X  |
|  +------------------+  +------------------+  |
|  | My phone         |  | Friend's iPhone  |  |
|  | Android Auto     |  | CarPlay          |  |
|  | On screen        |  | Tap to switch    |  |
|  +------------------+  +------------------+  |
|  Console star button: ready                  |
+----------------------------------------------+
```

A tap on the tile switches at once, without a second tap, because it is a deliberate choice of phone. The bottom line
says whether the ★ button is set up and, if not, what to change in IONIQ Tools.

## Parts

- **`phone-switch serve`** (Rust): started by `run.sh`. Holds all logic and state. Reads phones over D-Bus, sends the
  switch request, follows the progress file, shows result pop-ups. Serves JSON on `127.0.0.1` only. Asleep unless a
  request arrives or a switch is running.
- **`phone-switch press`** (Rust, same binary): called by `star.sh`. Tells `serve` about the press, prints one
  `RESULT:` line and exits within 2 seconds, also when `serve` is not running.
- **QML page**: asks `serve` for the phone list while open and sends taps. No logic of its own.
- **`run.sh`**: `start` launches `serve` and installs `star.sh`, only if there is none or the existing one is ours.
  `stop` ends `serve` and removes our `star.sh`.
- **`star.sh`**: runs `phone-switch press`. If the add-on's folder is gone, it deletes itself and says so. This is needed
  because IONIQ Tools never calls `run.sh stop` for an add-on whose folder was deleted by hand.
- **Packaging script**: builds the binary, rejects forbidden CPU instructions, writes `SHA256SUMS`, and produces the
  add-on folder.
- **All-in-one zip**: see below.

`serve` accepts only addresses from its own paired list, limits request size and time, and rejects requests that carry
an `Origin` header.

`run.sh` also runs when IONIQ Tools has fallen back to the stock Home screen after failed boots. So `serve` starts in
the background, is not restarted if it crashes, and touches nothing until it is asked to.

The order of recently used phones is kept in a small file outside the add-on's folder, because an update replaces that
folder. It survives a restart, holds addresses only and is written only when the order changes. Switches made outside the
add-on are noticed the next time ★ is pressed or the tile is opened, not in between.

Phone names stay in memory. Logs use shortened addresses, never names, and are size-limited on tmpfs.

If the Bluetooth service gives no name, the phone is called "Android phone" or "iPhone", with the last four characters
of its address when there are two of a kind.

## Repository and all-in-one zip

The add-ons live in the owner's public fork of `LocalPaperAI/ioniqApp`, in new files only: `addons/<id>/` and one workflow
of our own. The original stays the source for updates. (Fork: owner's wish. New files only: my call.)

The workflow is started by hand, for a new add-on version or a new official release:

1. Download `IONIQ-AIO-USB-Install.zip` from the newest stable addioCable release, or from a version typed in.
2. Check it against that release's `SHA256SUMS.txt`. Stop if it does not match.
3. Stop if the IONIQ Tools inside cannot install add-ons. Check its files for this, because some releases name it by
   commit and not by version.
4. Build and test every add-on and place each in `ioniqapp/addons/<id>/`. Stop if there are more than four, the limit in
   IONIQ Tools.
5. Leave every official file unchanged. Check all checksum files again in the finished zip.
6. Publish it on the fork's Releases page, naming the official version and the add-on versions inside.

IONIQ Tools therefore comes from the official zip, not from the fork. If the fork ever changes IONIQ Tools itself, this
has to change too.

Public repository rules: no logs, Wi-Fi passwords, Bluetooth addresses, phone names, jailbreak keys or Hyundai files.
Ignore rules inside `addons/` cover the usual ones. Commits use GitHub's no-reply address.

## Quality

- Test-driven: every line of code is written to make a failing test pass. (Owner's decision.)
- 100 % test coverage of all Rust code and shell scripts, with nothing excluded. (Owner's decision.) No tool measures QML
  coverage, so the page holds no rules and each of its states is tested by running the real page.
- The rules (press timing, choosing the phone, following progress, naming problems) are pure code. Files, clock and
  pop-ups sit behind interfaces with fakes. Bluetooth is tested against a real D-Bus daemon with a stand-in for the car's
  service.
- Strict types: enums for phone type, stage and problem. Clippy with warnings as errors.
- No underscore bindings (`let _ =`, `use X as _`, `_name`), enforced by a lint.
- Comments explain themselves without references to plans or tickets.
- QML is checked for ES5 only.
- Licence: GPL-3.0-or-later, so code from addioCable may be reused with credit.

## Car checks, parked

Before building, using what is installed already:

1. Switch both ways with the existing projection icon. Is it reliable, and how long does it take?
2. After a switch, do calls go to the new driver's phone?
3. Set the console ★ to `Script` with a two-line test script. Is the pop-up visible on top of CarPlay and Android Auto?
4. What does Hyundai's own ★ action do at the same time, and can it be set to phone projection?

If 1 fails, stop: the fault is in addioCable and this add-on cannot fix it. If 3 fails, the two-press flow needs another
way to show the message, and the design changes.

After building: the all-in-one zip installs from an otherwise empty stick, tile and icon appear, both directions switch, a single press changes nothing, a switched-off phone gives
the right message, a switch that finishes while the reverse camera is showing leaves the camera alone, uninstalling
IONIQ Tools leaves no `star.sh` or process behind, and after deleting only the add-on's folder and restarting, the next ★
press removes `star.sh`.

## Left to the builder

Port number (not 8787, 8788 or 7099), JSON format, crate choice, module layout, icon and exact page styling within the
car's look.
