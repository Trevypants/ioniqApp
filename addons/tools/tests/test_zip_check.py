from __future__ import annotations

import hashlib
import re
import runpy
import sys
import zipfile
from pathlib import Path

import pytest

SCRIPT = Path(__file__).parents[1] / "zip_check.py"
sys.path.insert(0, str(SCRIPT.parent))
import zip_check  # noqa: E402

PROGRAM = b"the program that was just built"
UPDATER = zip_check.UPDATER
COMFORT = zip_check.COMFORT
BRIDGE = b"#!/bin/sh\nSSID=Hyundai-CarPlay; PSK=__AUTO_PER_CAR_PSK__\n"


def sums(files: dict[str, bytes], folder: str) -> bytes:
    inside = {name[len(folder) :]: data for name, data in files.items() if name.startswith(folder)}
    # Like make-aio.sh, which leaves every checksum list out of the lists, at any depth.
    lines = [
        f"{hashlib.sha256(data).hexdigest()}  {name}\n"
        for name, data in sorted(inside.items())
        if name.rpartition("/")[2] != "SHA256SUMS"
    ]
    return "".join(lines).encode()


def good() -> dict[str, bytes]:
    files = {
        "payload.sh": b"a",
        "iap2/payload.sh": b"b",
        "iap2/iap2bt": PROGRAM,
        "iap2/iap2_bridge.sh": BRIDGE,
        "ioniqapp/payload.sh": b"c",
        "ioniqapp/addons/one/addon.conf": b"d",
    }
    files |= {f"{UPDATER}{name}": b"x" for name in ("addon.conf", "Updates.qml", "icon.png", "run.sh")}
    files[f"{UPDATER}updater"] = b"..." + zip_check.PUBLIC_KEY.read_bytes().strip() + b"..."
    files[f"{UPDATER}release.json"] = b'{"version": "aio-v1.3.0"}'
    files |= {f"{COMFORT}{name}": b"y" for name in zip_check.COMFORT_FILES}
    files[zip_check.CARD] = b"Loader { source: 'addons/comfort/Comfort.qml' }"
    version = re.search("^IONIQ_TOOLS_VERSION=(.*)$", zip_check.BUNDLE.read_text(), re.MULTILINE)
    files[zip_check.TOOLS_VERSION] = f"{version[1]}\n".encode()
    return signed(files)


def signed(files: dict[str, bytes]) -> dict[str, bytes]:
    files = {name: data for name, data in files.items() if not name.endswith("SHA256SUMS")}
    files["iap2/usb-wifi/etc/SHA256SUMS"] = b"checked by the car"
    for folder in ("iap2/", UPDATER, COMFORT, "ioniqapp/", ""):
        files[f"{folder}SHA256SUMS"] = sums(files, folder)
    return files | {"README-FIRST.txt": b"e", "deploy-all": b"1", "LICENSE": b"f", "NOTICE.md": b"g"}


def problems(tmp_path, files: dict[str, bytes]) -> list[str]:
    made = tmp_path / "made.zip"
    with zipfile.ZipFile(made, "w") as archive:
        for name, data in files.items():
            archive.writestr(name, data)
    program = tmp_path / "iap2bt"
    program.write_bytes(PROGRAM)
    return zip_check.problems(made, program, "aio-v1.3.0")


def test_a_good_zip(tmp_path):
    assert problems(tmp_path, good()) == []


@pytest.mark.parametrize(
    "missing",
    ["payload.sh", "deploy-all", "iap2/payload.sh", "iap2/iap2bt", "iap2/iap2_bridge.sh", "ioniqapp/payload.sh"],
)
def test_a_file_the_installer_needs_is_missing(tmp_path, missing):
    files = good()
    del files[missing]
    assert f"{missing} is missing" in problems(tmp_path, files)


def test_another_program_than_the_one_built(tmp_path):
    files = signed(good() | {"iap2/iap2bt": b"the official one"})
    assert problems(tmp_path, files) == ["iap2/iap2bt is not the program that was just built"]


def test_a_wrong_checksum(tmp_path):
    files = good() | {"ioniqapp/payload.sh": b"changed"}
    assert problems(tmp_path, files) == [
        "SHA256SUMS: ioniqapp/payload.sh does not match",
        "ioniqapp/SHA256SUMS: payload.sh does not match",
    ]


def test_a_file_without_a_checksum(tmp_path):
    files = good() | {"ioniqapp/extra": b"x", "extra": b"x"}
    assert problems(tmp_path, files) == [
        "SHA256SUMS: extra is not listed",
        "SHA256SUMS: ioniqapp/extra is not listed",
        "ioniqapp/SHA256SUMS: extra is not listed",
    ]


def test_a_checksum_without_a_file_or_a_list(tmp_path):
    files = good()
    del files["ioniqapp/addons/one/addon.conf"]
    del files["iap2/SHA256SUMS"]
    assert problems(tmp_path, files) == [
        "SHA256SUMS: ioniqapp/addons/one/addon.conf does not match",
        "iap2/SHA256SUMS is missing",
        "ioniqapp/SHA256SUMS: addons/one/addon.conf does not match",
    ]


@pytest.mark.parametrize("name", ["../x", "/x", "a/../../x", "a\\b"])
def test_a_path_out_of_the_stick(tmp_path, name):
    assert f"{name} is no safe path" in problems(tmp_path, good() | {name: b"x"})


def test_a_wifi_password_of_the_builder(tmp_path):
    files = signed(good() | {"iap2/iap2_bridge.sh": b"SSID=Hyundai-CarPlay; PSK=secret\n"})
    assert problems(tmp_path, files) == ["iap2/iap2_bridge.sh does not make a password per car"]


def test_files_of_hyundai(tmp_path):
    files = signed(good() | {"ioniqapp/qml/Home.qml": b"x"})
    assert problems(tmp_path, files) == ["ioniqapp/qml/Home.qml belongs to Hyundai"]


def test_more_add_ons_than_the_car_shows(tmp_path):
    more = {f"ioniqapp/addons/{name}/addon.conf": b"NAME=x\nPAGE=x.qml\n" for name in "1234"}
    assert problems(tmp_path, signed(good() | more)) == []
    more["ioniqapp/addons/5/addon.conf"] = b"PAGE=x.qml"
    assert problems(tmp_path, signed(good() | more)) == ["5 add-ons with a tile: IONIQ Tools shows 4 at most"]


def test_without_the_updater_the_next_version_needs_a_stick(tmp_path):
    files = good()
    del files[f"{UPDATER}updater"]
    del files[f"{UPDATER}run.sh"]
    assert problems(tmp_path, signed(files)) == [f"{UPDATER}run.sh is missing", f"{UPDATER}updater is missing"]


def test_an_updater_that_does_not_know_what_it_is(tmp_path):
    files = signed(good() | {f"{UPDATER}release.json": b'{"version": "aio-v1.2.0"}'})
    assert problems(tmp_path, files) == [f"{UPDATER}release.json is not aio-v1.3.0"]


def test_an_updater_with_another_key(tmp_path):
    files = signed(good() | {f"{UPDATER}updater": b"a key for tests"})
    assert problems(tmp_path, files) == [f"{UPDATER}updater does not know our key"]


def test_an_updater_that_the_car_would_leave_out(tmp_path):
    files = good()
    files[f"{UPDATER}SHA256SUMS"] = files[f"{UPDATER}SHA256SUMS"].replace(b"run.sh", b"walk.sh")
    assert problems(tmp_path, files) == [
        f"{UPDATER}SHA256SUMS: run.sh is not listed",
        f"{UPDATER}SHA256SUMS: walk.sh does not match",
    ]


def test_it_runs_as_a_script(tmp_path, monkeypatch, capsys):
    assert problems(tmp_path, good()) == []
    arguments = ["zip_check.py", str(tmp_path / "made.zip"), str(tmp_path / "iap2bt"), "aio-v1.3.0"]
    monkeypatch.setattr(sys, "argv", arguments)
    with pytest.raises(SystemExit) as ended:
        runpy.run_path(str(SCRIPT), run_name="__main__")
    assert ended.value.code == 0
    (tmp_path / "iap2bt").write_bytes(b"other")
    assert zip_check.main(arguments[1:]) == 1
    assert "not the program" in capsys.readouterr().err


def test_the_seats_are_there_and_the_card_loads_them(tmp_path):
    files = good()
    del files[f"{COMFORT}comfort"]
    files[zip_check.CARD] = b"the original card"
    assert problems(tmp_path, signed(files)) == [
        f"{COMFORT}comfort is missing",
        "ioniqapp/ui/IoniqSplitPanel.qml does not load the seats",
    ]


def test_the_version_that_the_updater_will_look_for(tmp_path):
    files = good()
    wanted = files[zip_check.TOOLS_VERSION].decode().strip()
    files[zip_check.TOOLS_VERSION] = f"{wanted}-dirty\n".encode()
    assert problems(tmp_path, signed(files)) == [f"ioniqapp/bin/version.txt says {wanted}-dirty and not {wanted}"]
