# Add-ons

An add-on is a separate app with its own tile on the Home screen, next to IONIQ Control and Terminal. It lives in its own folder and its own project, so features for one car do not have to be part of IONIQ Tools.

## Folder

`/rw_data/ioniqapp/addons/<id>/`, without subfolders:

| File | |
|---|---|
| `addon.conf` | `NAME=` tile text, `PAGE=` QML file, `ICON=` 99x99 PNG. `<id>` and file names: letters, digits, `.`, `_`, `-` |
| the QML page | 1920x720, QtQuick 2.4. Emit `closeRequested()` to go back to Home |
| `run.sh` | Optional. Called as root with `start` at boot and `stop` before an update or uninstall |
| `SHA256SUMS` | Checked when installing from USB |

Home loads up to four add-ons in alphabetical order. On supported Home layouts, [move the tiles in the Home editor](home-tiles.md). Home remembers each add-on by folder name, so installing another add-on earlier in the alphabet leaves existing tiles in place.

On other layouts, tiles use the next free slots on the last page or start a new page. Home supports up to three app pages. A full menu can leave a tile hidden. Invalid folders are skipped and logged in `/tmp/ioniqapp-boot.log`.

The page runs inside Hyundai's Home app: a page that hangs also hangs Home. Do slow work in a program started by `run.sh` and read the results over `http://127.0.0.1:<port>`. Ports 8787 and 8788 are taken.

## Install, update and remove

Put the folder in `ioniqapp/addons/` on an IONIQ Tools install stick and install as usual. To remove one, delete its folder in the Terminal app and restart the head unit. Uninstalling IONIQ Tools removes all add-ons.

## Community Add-ons

Third-party add-ons maintained by the community (installed and supported separately from IONIQ Tools):

- **[ngrin-sim](https://github.com/robotman0524/ngrin-sim)** (`addons/enginesound`, `127.0.0.1:8789`, GPL-3.0): Procedural engine sound synthesizer with paddle-shift support using read-only SocketCAN and ALSA audio output (early test build verified on IONIQ 6 Gen5W_L).
