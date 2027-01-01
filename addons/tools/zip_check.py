"""Looks into the finished zip before anybody puts it into a car.

Usage: zip_check.py <zip> <iap2bt> <version>        <iap2bt> is the program that was just built

Exit 0 = fine, 1 = something is wrong with it.
"""

from __future__ import annotations

import hashlib
import json
import sys
import zipfile
from pathlib import Path, PurePosixPath

PROGRAM = "iap2/iap2bt"
BRIDGE = "iap2/iap2_bridge.sh"
NEEDED = ("payload.sh", "deploy-all", "iap2/payload.sh", PROGRAM, BRIDGE, "ioniqapp/payload.sh")
PASSWORD_PER_CAR = b"SSID=Hyundai-CarPlay; PSK=__AUTO_PER_CAR_PSK__"
SUMS = "SHA256SUMS"
FOLDERS_WITH_SUMS = ("", "iap2/", "ioniqapp/")
# Added after the checksums were made, by addioCable's make-aio.sh. It also leaves out every checksum list.
NOT_LISTED = {"README-FIRST.txt", "deploy-all", "LICENSE", "NOTICE.md"}
ADDONS = "ioniqapp/addons/"
MOST_TILES = 4
UPDATER = f"{ADDONS}updater/"
UPDATER_FILES = ("addon.conf", "Updates.qml", "icon.png", "run.sh", "updater", "release.json")
COMFORT = f"{ADDONS}comfort/"
COMFORT_FILES = ("addon.conf", "Comfort.qml", "run.sh", "comfort")
CARD = "ioniqapp/ui/IoniqSplitPanel.qml"
TOOLS_VERSION = "ioniqapp/bin/version.txt"
BUNDLE = Path(__file__).parents[1] / "bundle.env"
PUBLIC_KEY = Path(__file__).parents[1] / "updater/keys/release.pub"


def is_safe(name: str) -> bool:
    return not (name.startswith("/") or "\\" in name or ".." in PurePosixPath(name).parts)


def wrong_sums(files: dict[str, bytes], folder: str) -> list[str]:
    list_name = f"{folder}{SUMS}"
    if list_name not in files:
        return [f"{list_name} is missing"]
    listed = {}
    for line in files[list_name].decode().splitlines():
        digest, _, name = line.partition("  ")
        listed[name] = digest
    here = {name[len(folder) :]: data for name, data in files.items() if name.startswith(folder)}
    lists = {name for name in here if PurePosixPath(name).name == SUMS}
    unlisted = sorted(set(here) - set(listed) - lists - (NOT_LISTED if folder == "" else set()))
    different = [
        name
        for name, digest in sorted(listed.items())
        if name not in here or hashlib.sha256(here[name]).hexdigest() != digest
    ]
    return [f"{list_name}: {name} is not listed" for name in unlisted] + [
        f"{list_name}: {name} does not match" for name in different
    ]


def wrong_updater(files: dict[str, bytes], version: str) -> list[str]:
    """The add-on that fetches the next version. Without it, or with a wrong one, that takes a USB stick again."""
    here = {name[len(UPDATER) :]: data for name, data in files.items() if name.startswith(UPDATER)}
    found = [f"{UPDATER}{name} is missing" for name in UPDATER_FILES if name not in here]
    if found:
        return found
    found = wrong_sums(files, UPDATER)
    if json.loads(here["release.json"]) != {"version": version}:
        found.append(f"{UPDATER}release.json is not {version}")
    if PUBLIC_KEY.read_bytes().strip() not in here["updater"]:
        found.append(f"{UPDATER}updater does not know our key")
    return found


def wrong_comfort(files: dict[str, bytes]) -> list[str]:
    """The seats on the card beside Android Auto: the add-on, and the original card with our change that loads it."""
    found = [f"{COMFORT}{name} is missing" for name in COMFORT_FILES if f"{COMFORT}{name}" not in files]
    if not found:
        found = wrong_sums(files, COMFORT)
    if b"addons/comfort/Comfort.qml" not in files.get(CARD, b""):
        found.append(f"{CARD} does not load the seats")
    return found


def wrong_version(files: dict[str, bytes]) -> list[str]:
    """After an installation the updater compares this file with the version that it wanted."""
    lines = BUNDLE.read_text(encoding="utf-8").splitlines()
    wanted = next(line.partition("=")[2] for line in lines if line.startswith("IONIQ_TOOLS_VERSION="))
    found = files.get(TOOLS_VERSION, b"nothing").decode().strip()
    return [] if found == wanted else [f"{TOOLS_VERSION} says {found} and not {wanted}"]


def problems(made: Path, program: Path, version: str) -> list[str]:
    with zipfile.ZipFile(made) as archive:
        files = {name: archive.read(name) for name in archive.namelist()}
    found = [f"{name} is no safe path" for name in files if not is_safe(name)]
    found += [f"{name} is missing" for name in NEEDED if name not in files]
    for folder in FOLDERS_WITH_SUMS:
        found += wrong_sums(files, folder)
    if PROGRAM in files and files[PROGRAM] != program.read_bytes():
        found.append(f"{PROGRAM} is not the program that was just built")
    if BRIDGE in files and PASSWORD_PER_CAR not in files[BRIDGE].splitlines():
        found.append(f"{BRIDGE} does not make a password per car")
    found += [f"{name} belongs to Hyundai" for name in files if name.startswith("ioniqapp/qml/")]
    confs = [data for name, data in files.items() if name.startswith(ADDONS) and name.endswith("/addon.conf")]
    tiles = sum(line.startswith(b"PAGE=") for conf in confs for line in conf.splitlines())
    if tiles > MOST_TILES:
        found.append(f"{tiles} add-ons with a tile: IONIQ Tools shows {MOST_TILES} at most")
    found += wrong_updater(files, version)
    found += wrong_comfort(files)
    found += wrong_version(files)
    return found


def main(arguments: list[str]) -> int:
    made, program, version = arguments
    found = problems(Path(made), Path(program), version)
    for one in found:
        print(f"❌ {one}", file=sys.stderr)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
