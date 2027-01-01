"""shell_coverage.py <folder of kcov> <addons>: fails if a line of one of our shell scripts has no test.

Left out: check.sh, which starts this measurement, and car-test, which the owner runs by hand.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

LEFT_OUT = {"tests", "target", "car-test", "check.sh"}


def untested(folder: Path, addons: Path) -> list[str]:
    report = folder / "kcov-merged" / "coverage.json"
    files = json.loads(report.read_text())["files"] if report.exists() else []
    percents = {Path(file["file"]).resolve(): file["percent_covered"] for file in files}
    found = []
    for script in sorted(addons.rglob("*.sh")):
        name = script.relative_to(addons)
        if LEFT_OUT.intersection(name.parts):
            continue
        percent = percents.get(script.resolve())
        if percent is None:
            found.append(f"{name}: no test runs it")
        elif float(percent) < 100:
            found.append(f"{name}: {percent} %")
    return found


if __name__ == "__main__":
    problems = untested(Path(sys.argv[1]), Path(sys.argv[2]))
    print("\n".join(problems) or "every line of the shell scripts is tested")
    sys.exit(1 if problems else 0)
