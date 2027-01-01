"""Makes the folder of an add-on, as it goes into the zip.

Usage: package.py <add-on> <program> <version> <folder>        <program> is the one built for the car
"""

from __future__ import annotations

import hashlib
import json
import shutil
import sys
from pathlib import Path

ADDONS = Path(__file__).parents[1]
sys.path.insert(0, str(ADDONS.parent / "ui"))
import _icon_common as icons  # noqa: E402

# An arrow that comes down into a tray, each line from one point to another
ARROW = ((0, -36, 0, 10), (-19, -8, 0, 11), (19, -8, 0, 11))
TRAY = ((-34, 14, -34, 32), (-34, 32, 34, 32), (34, 32, 34, 14))


def picture(x: float, y: float, _theme: str) -> tuple[float, float]:
    """How far a point is from the tray and from the arrow."""
    arrow, tray = (min(icons.sd_segment(x, y, *line) for line in lines) for lines in (ARROW, TRAY))
    return tray - 3.2, arrow - 4


def package(addon: str, program: Path, version: str, folder: Path) -> None:
    folder.mkdir(parents=True)
    for file in sorted((ADDONS / addon / "package").iterdir()):
        shutil.copyfile(file, folder / file.name)
    shutil.copyfile(program, folder / addon)
    for name in ("run.sh", addon):
        (folder / name).chmod(0o755)
    if addon == "updater":
        (folder / "release.json").write_text(json.dumps({"version": version}) + "\n", encoding="utf-8")
        icons.write_icon_png(folder / "icon.png", icons.render(picture, "hyundai"))
    sums = [f"{hashlib.sha256(file.read_bytes()).hexdigest()}  {file.name}\n" for file in sorted(folder.iterdir())]
    (folder / "SHA256SUMS").write_text("".join(sums), encoding="utf-8")


def main(arguments: list[str]) -> int:
    addon, program, version, folder = arguments
    package(addon, Path(program), version, Path(folder))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
