"""The whole way without a car: the card of IONIQ Tools with our row in it, the real program, and a stand-in for the car.

Usage: car.py <program>        in a container, with NET_ADMIN

The stand-in for addioCable's program gives each command to the stand-in for the car, which does what it is told and
says so on a real, but virtual, network. The test of the card (tst_card.qml) writes to /tmp/car what else happens there.
"""

from __future__ import annotations

import io
import os
import shutil
import subprocess
import sys
import tarfile
import time
import urllib.request
from pathlib import Path

import network

ADDON = Path(__file__).parents[1]
INSTALLED = Path("/rw_data/ioniqapp")
SENDER = Path("/rw_data/om/iap2/iap2vs")
CAR = Path("/tmp/car")
CARD = Path("/a/b/c/d/Card.qml")
SEATS = {"driver": 0x496, "passenger": 0x475}


class Car:
    """What it has and does. It says so all the time, like the real one."""

    def __init__(self) -> None:
        self.speaks = False
        self.obeys = True
        self.seats = {"driver": 6 | 2 << 3, "passenger": 6 | 2 << 3}
        self.wheel = False

    def happens(self, name: str) -> None:
        """Something that the test wants: `seat-driver-<byte>`, `wheel-on`, `speaks-off`, `obeys-off`..."""
        what, *rest = name.split("-")
        if what == "seat":
            self.seats[rest[0]] = int(rest[1])
        else:
            setattr(self, what, rest[0] == "on")

    def told(self, words: list[str]) -> None:
        if words[0] != "call-pair" or not self.obeys:
            return
        down = bytes.fromhex(words[2])
        if down[:2] == b"\x04\xca":
            self.wheel = not self.wheel
            return
        for name, number in (("driver", down[7] >> 4), ("passenger", down[7] & 15)):
            if number != 15:
                self.seats[name] = self.seats[name] & 7 | number << 3

    def says(self) -> None:
        if self.speaks:
            network.send(0x380, bytes(8))
            for name, number in SEATS.items():
                network.send(number, bytes([self.seats[name], *bytes(7)]))
            network.send(0x418, bytes([0, 4 * self.wheel, *bytes(6)]))


def original_pages() -> None:
    """The pages of IONIQ Tools in the version that the zip is built from."""
    lines = (ADDON.parent / "bundle.env").read_text(encoding="utf-8").splitlines()
    of = dict(line.split("=") for line in lines if "=" in line)
    commit, project = of["IONIQ_TOOLS_COMMIT"], of["IONIQ_TOOLS_REPOSITORY"]
    here = ["git", "-c", "safe.directory=*", "-C", ADDON, "archive", "--prefix=x/", f"{commit}:"]
    local = subprocess.run([*here, "ui"], capture_output=True, check=False)
    packed = local.stdout
    if local.returncode:
        with urllib.request.urlopen(f"https://codeload.github.com/{project}/tar.gz/{commit}", timeout=60) as answer:
            packed = answer.read()
    with tarfile.open(fileobj=io.BytesIO(packed)) as archive:
        for member in archive:
            _, _, name = member.name.partition("/")
            if member.isfile() and name.startswith("ui/"):
                file = INSTALLED / name
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_bytes(archive.extractfile(member).read())


def prepare() -> None:
    original_pages()
    subprocess.run(["git", "apply", "--verbose", ADDON / "card.patch"], cwd=INSTALLED, check=True)
    CARD.parent.mkdir(parents=True)
    shutil.copy(INSTALLED / "ui/IoniqSplitPanel.qml", CARD)
    shutil.copytree(ADDON / "package", INSTALLED / "addons/comfort")
    SENDER.parent.mkdir(parents=True)
    SENDER.write_text('#!/bin/sh\necho "$*" > "/tmp/car/$$.new" && mv "/tmp/car/$$.new" "/tmp/car/$$.told"\n', encoding="utf-8")
    SENDER.chmod(0o755)
    CAR.mkdir()


def main(program: str) -> int:
    network.make()
    prepare()
    car, calls = Car(), []
    with subprocess.Popen([program, "serve"]) as running:
        reads_files = os.environ | {"QML_XHR_ALLOW_FILE_READ": "1"}
        test = subprocess.Popen(["qmltestrunner", "-input", ADDON / "tests/tst_card.qml"], env=reads_files)
        while test.poll() is None:
            for file in sorted(CAR.glob("*.png")):
                file.unlink()
                car.happens(file.stem)
            for file in sorted(CAR.glob("*.told")):
                calls.append(file.read_text(encoding="utf-8").split())
                file.unlink()
                car.told(calls[-1])
            car.says()
            time.sleep(0.05)
        running.terminate()
    # Every press was let go, and nothing else was ever sent
    for call in calls:
        assert call == ["ask-initial"] or (call[0] == "call-pair" and len(call) == 4), call
    print(f"{len(calls)} commands reached the car")
    return test.returncode


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
