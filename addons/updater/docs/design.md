# Updates over Wi-Fi: design

Issue: #16

"My call" = a choice made while writing, open to change.

## Intent

The owner wants new versions in the car without carrying a USB stick back and forth. A merge already makes a finished zip.
This add-on finds and fetches it by itself, and installs it in the parked car after one tap.

**Not wanted:** installing while driving or without a tap, wireless CarPlay or Android Auto that starts later,
or a car that needs a computer to be repaired.

## What the driver sees

A message when the car starts, if a new version is ready: "Version 1.3.0 is ready. Open Updates to install it." Once per
version. And a Home tile, "Updates".

| Situation | The page says |
| --- | --- |
| Opened | The version in the car, when it last looked, "Look now", and a switch for looking by itself (on) |
| Looking | Joins a saved Wi-Fi network if needed. Wireless CarPlay and Android Auto pause meanwhile, and the page says so |
| Something new | Version, what is new, whether it was accepted or is not yet tried, and "Install" |
| Installing | "Takes 2 to 4 minutes, then the screen restarts. Do not switch the car off" |
| After the restart | "Installed", or what went wrong, and "Back to the version before" |
| Not parked | Everything can be read, "Install" is off |

## Approaches

1. **An add-on that fetches the zip itself.** One tap, new files only, works with the installers as they are. **Chosen.**
2. A page inside IONIQ Control. Looks more like one app, but changes the original's biggest file, so updates would conflict.
3. The phone sends the zip to the car. Needs no Wi-Fi network, but takes many steps on the phone each time.

## When it looks by itself

The car has one Wi-Fi radio. It is either the hotspot for wireless CarPlay and Android Auto, or connected to a network, not
both. Looking during the start would keep the phone waiting, on every day that it looks. So:

- It looks after a drive: the car is switched off, no phone is connected, and the screen's computer is still on.
- Once a day. When that failed, for example because no saved network was in range, again after 3 hours at the earliest:
  each look takes the hotspot away for a while. It fetches and checks the new version right away. (My call.)
- The hotspot must come back. That it is owed is written down first, and it is tried again until it is there.
- The message comes at the next start, from what is already in the car. That needs no network.
- If the car is switched on meanwhile, it stops at once and the hotspot comes back. What was fetched so far is thrown away.
  A phone cannot connect meanwhile: the hotspot is off.
- Opening a door wakes the screen too. It only looks after the car was really on, once for each drive.

If the computer goes off too soon after a drive, the fallback is looking at the start, once a day. That does delay the
phone, so it is only built if needed and with the owner's yes.

## How it works

1. **Look:** ask GitHub for this repository's releases. The newest is offered if it is newer than the one in the car, also
   when it is not yet accepted: this is the car it is tried in. (My call.)
2. **Fetch:** the install zip, about 8 MB, and a small signed file with its version, size and checksum.
3. **Check:** the signature, the size, the checksum, the paths inside the zip, and the free space. Anything wrong: delete it.
4. **Keep a way back:** the package of the version in the car is kept too. It is fetched first if it is not there.
5. **Install:** unpack into a folder on the car's own storage and start the zip's `payload.sh` with that folder. Both
   installers take the folder as an argument, check every file again, and restart the screen, as with a stick.
6. **After the restart:** compare the versions in the car with the ones that were wanted, for addioCable and IONIQ Tools
   each, and show the result.

The installer stops all add-ons, this one too. So the installation runs as a process of its own, from a copy.

## Safety

- **Signed.** GitHub signs each release with a key that only the release job on `main` can use. The car has the public half
  and refuses everything else. No copy of the key is kept elsewhere: if it is lost, a stick brings a new one. (My call.)
- **Parked only.** "Install" needs a clear sign that the car is in P and stands still. No sign counts as driving.
- **Never installs by itself.** It looks and fetches alone, but without a tap nothing in the car changes.
- **Parked is asked twice:** before unpacking, and again right before the installer starts.
- **Interrupted:** nothing in the car changes before the package is complete and checked. If the installation itself is
  cut off, the page offers to run it again. It does not do so alone, so a bad package cannot repeat itself.
- **A USB stick always works,** also when this add-on does not.
- GitHub sees the address of the network, as with any website. Nothing about the car or its driver is sent. Wi-Fi
  passwords stay in IONIQ Tools: the add-on only asks it to join a saved network.

## Parts

- One static Rust program: the rules, a small local server for the page, and the installation. TLS is built in, because the
  car's own is too old.
- One QML page, `run.sh`, and an icon.
- In the pipelines: the zip gets the add-on and its own version number, and the release job signs.

## Tests

- Test first, 100 % coverage of the Rust code and the shell scripts, as for the phone switch.
- A stand-in for GitHub gives: no network, a slow or cut-off download, a wrong signature, size or checksum, an older
  version, a path out of the folder, and a full disk.
- The whole way with a real release zip in a container, up to the start of `payload.sh`. Hyundai's own files are not there,
  so the installation itself can only be tried in the car.

## Only known in the car

- Which signal says "P and standing still" on this car. The logs of #2 can show it. Until then "Install" stays off.
- Whether both installers work from the car's own storage. The code says so, nobody has tried it.
- How long the screen's computer stays on after a drive. Whether the car is switched on is known: the app manager answers
  `ask_ign_status`, and IONIQ Tools uses it.
- Whether looking for updates and returning to wireless CarPlay goes smoothly.
- Whether the home network reaches the parked car.

## Order

1. The rules: versions, signature, checks, unpacking.
2. Look and fetch, with the stand-in for GitHub.
3. The installation and what follows the restart.
4. The page, the icon and the pipelines.
5. In the car. The version that brings this add-on needs a stick one last time.
