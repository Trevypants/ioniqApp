from __future__ import annotations

import json
import runpy
import sys
from pathlib import Path

import pytest

SCRIPT = Path(__file__).parents[1] / "shell_coverage.py"
sys.path.insert(0, str(SCRIPT.parent))
import shell_coverage  # noqa: E402


@pytest.fixture
def addons(tmp_path: Path) -> Path:
    for name in ["tools/a.sh", "updater/package/run.sh", "tools/tests/a.sh", "tools/check.sh", "x/car-test/star.sh", "x/target/b.sh"]:
        path = tmp_path / "addons" / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("#!/bin/sh\n")
    return tmp_path / "addons"


def report(tmp_path: Path, percents: dict[str, str]) -> Path:
    path = tmp_path / "all" / "kcov-merged" / "coverage.json"
    path.parent.mkdir(parents=True)
    files = [{"file": str(tmp_path / "addons" / name), "percent_covered": percent} for name, percent in percents.items()]
    path.write_text(json.dumps({"files": files}))
    return tmp_path / "all"


def run(monkeypatch: pytest.MonkeyPatch, folder: Path, addons: Path) -> object:
    monkeypatch.setattr(sys, "argv", ["shell_coverage.py", str(folder), str(addons)])
    with pytest.raises(SystemExit) as stopped:
        runpy.run_path(str(SCRIPT), run_name="__main__")
    return stopped.value.code


def test_everything_covered(tmp_path: Path, addons: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    folder = report(tmp_path, {"tools/a.sh": "100.00", "updater/package/run.sh": "100.00"})
    assert run(monkeypatch, folder, addons) == 0


def test_a_script_with_untested_lines(tmp_path: Path, addons: Path) -> None:
    folder = report(tmp_path, {"tools/a.sh": "99.50", "updater/package/run.sh": "100.00"})
    assert shell_coverage.untested(folder, addons) == ["tools/a.sh: 99.50 %"]


def test_a_script_that_no_test_runs(tmp_path: Path, addons: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]) -> None:
    folder = report(tmp_path, {"tools/a.sh": "100.00"})
    assert run(monkeypatch, folder, addons) == 1
    assert "updater/package/run.sh: no test runs it" in capsys.readouterr().out


def test_without_any_shell_test_every_script_is_untested(tmp_path: Path, addons: Path) -> None:
    assert shell_coverage.untested(tmp_path / "nothing", addons) == [
        "tools/a.sh: no test runs it",
        "updater/package/run.sh: no test runs it",
    ]
