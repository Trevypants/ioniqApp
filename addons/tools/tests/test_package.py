from __future__ import annotations

import hashlib
import json
import runpy
import struct
import sys
from pathlib import Path

import pytest

SCRIPT = Path(__file__).parents[1] / "package.py"
sys.path.insert(0, str(SCRIPT.parent))
import package  # noqa: E402


def test_the_picture_is_an_arrow_in_a_tray():
    for x, y in ((0, 0), (-19, -8), (-34, 20), (0, 32)):
        assert min(package.picture(x, y, "hyundai")) < 0
    for x, y in ((0, 22), (30, -20), (45, 45)):
        assert min(package.picture(x, y, "hyundai")) > 0


def test_the_folder_is_complete(tmp_path, monkeypatch):
    program = tmp_path / "built"
    program.write_bytes(b"the program")
    folder = tmp_path / "addons/updater"
    monkeypatch.setattr(sys, "argv", ["package.py", "updater", str(program), "aio-v1.3.0", str(folder)])
    with pytest.raises(SystemExit) as end:
        runpy.run_path(str(SCRIPT), run_name="__main__")
    assert end.value.code == 0

    files = {file.name: file.read_bytes() for file in folder.iterdir()}
    assert sorted(files) == ["SHA256SUMS", "Updates.qml", "addon.conf", "icon.png", "release.json", "run.sh", "updater"]
    assert files["updater"] == b"the program"
    assert json.loads(files["release.json"]) == {"version": "aio-v1.3.0"}
    # IONIQ Tools leaves out an add-on whose page or icon is not there
    conf = dict(line.split("=") for line in files["addon.conf"].decode().splitlines())
    assert conf["PAGE"] in files
    assert conf["ICON"] in files
    assert struct.unpack("!II", files["icon.png"][16:24]) == (99, 99)
    assert all((folder / name).stat().st_mode & 0o111 for name in ("run.sh", "updater"))
    sums = dict(reversed(line.split("  ")) for line in files.pop("SHA256SUMS").decode().splitlines())
    assert sums == {name: hashlib.sha256(data).hexdigest() for name, data in files.items()}


def test_an_add_on_without_a_tile_has_no_icon(tmp_path):
    program = tmp_path / "built"
    program.write_bytes(b"the program")
    package.package("comfort", program, "aio-v1.3.0", tmp_path / "comfort")
    files = sorted(file.name for file in (tmp_path / "comfort").iterdir())
    assert files == ["Comfort.qml", "SHA256SUMS", "addon.conf", "comfort", "run.sh"]
