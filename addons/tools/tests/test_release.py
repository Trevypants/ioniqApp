from __future__ import annotations

import hashlib
import json
import os
import runpy
import subprocess
import sys
from pathlib import Path

import pytest

SCRIPT = Path(__file__).parents[1] / "release.py"
sys.path.insert(0, str(SCRIPT.parent))
import release  # noqa: E402

BUNDLE = """# What the zip is built from
ADDIOCABLE_REPOSITORY=Trevypants/addioCable-HyundaiCarplay
ADDIOCABLE_VERSION=car-v1.2.104-1
ADDIOCABLE_COMMIT=58c3fa27255135a5a4a902fe3c2f7d9b8aad6e2c
IONIQ_TOOLS_REPOSITORY=LocalPaperAI/ioniqApp
IONIQ_TOOLS_VERSION=v2.8.66
IONIQ_TOOLS_COMMIT=cc8f70a465bf2570656bae766ff8f5c232195edb
"""


def git(*args: str) -> str:
    done = subprocess.run(["git", *args], capture_output=True, text=True, check=True)
    return done.stdout.strip()


@pytest.fixture
def repo(tmp_path, monkeypatch):
    # A hook runs with git's own variables set; they would point at the real repository.
    for name in [one for one in os.environ if one.startswith("GIT_")]:
        monkeypatch.delenv(name)
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", os.devnull)
    monkeypatch.chdir(tmp_path)
    git("init", "-q", "-b", "main")
    git("config", "user.name", "Test")
    git("config", "user.email", "test@example.com")
    git("commit", "-q", "--allow-empty", "-m", "feat: the original project")
    Path("addons/tools").mkdir(parents=True)
    Path("addons/tools/release.py").write_text("x")
    Path("addons/bundle.env").write_text(BUNDLE)
    git("add", ".")
    return tmp_path


def commit(message: str) -> str:
    git("commit", "-q", "--allow-empty", "-m", message)
    return git("rev-parse", "HEAD")


def written(message: str) -> str:
    Path("message").write_text(message)
    return "message"


@pytest.mark.parametrize(
    "title",
    [
        "feat: a tile",
        "fix(maps): the range",
        "feat!: another folder",
        "docs(pipelines): say why",
        "ci: a check",
    ],
)
def test_a_title_with_a_known_word_is_fine(repo, title):
    assert release.check_title(written(f"{title}\n\nWhy.\n")) == []


@pytest.mark.parametrize("title", ["Add a tile", "feat a tile", "feat:", "feature: a tile", "", "feat:x"])
def test_a_title_without_one_is_refused(repo, title):
    (told,) = release.check_title(written(f"{title}\n\nfeat: not the title\n"))
    assert "feat" in told


def test_a_merge_keeps_its_own_title(repo):
    commit("feat: one")
    git("switch", "-q", "-c", "other", "HEAD~1")
    commit("fix: two")
    git("merge", "-q", "--no-commit", "--no-ff", "main")
    assert release.check_title(written("Merge the updates\n")) == []


def test_only_our_own_commits_need_a_word(repo):
    base = git("rev-parse", "HEAD")
    git("rm", "-q", "--cached", "addons/tools/release.py")
    commit("An update of the original project")
    git("add", ".")
    commit("feat: ours")
    assert release.check_titles(base, "HEAD") == []
    commit("Ours too")
    broken = release.check_titles(base, "HEAD")
    assert len(broken) == 2
    assert broken[0].endswith("Ours too")


@pytest.mark.parametrize(
    ("messages", "want"),
    [
        (["fix: a"], "aio-v1.2.4"),
        (["perf: a"], "aio-v1.2.4"),
        (["revert: a"], "aio-v1.2.4"),
        (["fix: a", "feat: b", "docs: c"], "aio-v1.3.0"),
        (["feat(x): a", "fix(y)!: b"], "aio-v2.0.0"),
        (["docs: a", "ci: b"], None),
        ([], None),
    ],
)
def test_the_version_follows_from_the_commits(repo, messages, want):
    commit("feat: before")
    git("tag", "aio-v1.2.3")
    git("tag", "v9.0.0")
    for message in messages:
        commit(message)
    assert release.next_release() == want


def test_the_highest_number_is_the_last_version(repo):
    commit("feat: a")
    for tag in ["aio-v1.9.0", "aio-v1.10.0", "aio-v1.10.0-test"]:
        git("tag", tag)
    commit("fix: b")
    assert release.next_release() == "aio-v1.10.1"


def test_a_version_on_another_branch_does_not_count(repo):
    commit("feat: a")
    git("tag", "aio-v1.0.0")
    git("switch", "-q", "-c", "other")
    commit("feat: b")
    git("tag", "aio-v5.0.0")
    git("switch", "-q", "main")
    commit("fix: c")
    assert release.next_release() == "aio-v1.0.1"


def test_the_first_version_needs_a_change_of_ours(repo):
    commit("docs: only words")
    assert release.next_release() is None
    commit("fix: something")
    assert release.next_release() == "aio-v1.0.0"


def test_the_notes_say_what_is_new_and_what_is_inside(repo):
    commit("feat: before")
    git("tag", "aio-v1.0.0")
    commit("feat(maps): count with the car's consumption")
    commit("fix!: the tile")
    commit("docs: words")
    notes = release.notes()
    assert "## New\n\n- count with the car's consumption\n" in notes
    assert "## Fixed\n\n- the tile (needs attention)\n" in notes
    assert "words" not in notes
    assert "before" not in notes
    assert "car-v1.2.104-1" in notes
    assert "v2.8.66" in notes
    assert "unofficial" in notes
    assert "usb-wifi-source" in notes


def test_notes_leave_out_an_empty_part(repo):
    commit("fix: the tile")
    assert "## New" not in release.notes()


def test_the_manifest_describes_the_zip(repo, tmp_path, capsys):
    git("tag", "aio-v1.2.0")
    commit("feat(maps): count with the car's consumption")
    commit("docs: words")
    made = tmp_path / "aio-v1.3.0-USB-Install.zip"
    made.write_bytes(b"zip")
    assert release.main(["manifest", str(made)]) == 0
    assert json.loads(capsys.readouterr().out) == {
        "format": 1,
        "version": "aio-v1.3.0",
        "zip": "aio-v1.3.0-USB-Install.zip",
        "size": 3,
        "sha256": hashlib.sha256(b"zip").hexdigest(),
        "ioniq_tools": "v2.8.66",
        "addiocable": "car-v1.2.104-1",
        "notes": "Count with the car's consumption",
    }


@pytest.mark.parametrize("message", ["fix: a", "docs: a"])
def test_a_manifest_for_another_version_is_an_error(repo, tmp_path, message):
    git("tag", "aio-v1.2.0")
    commit(message)
    with pytest.raises(release.board.BoardError, match="is not the zip of"):
        release.manifest(str(tmp_path / "aio-v1.3.0-USB-Install.zip"))


def test_a_bundle_file_without_a_version_is_an_error(repo):
    Path("addons/bundle.env").write_text("ADDIOCABLE_VERSION=car-v1.2.104-1\n")
    commit("fix: a")
    with pytest.raises(release.board.BoardError, match="IONIQ_TOOLS_VERSION"):
        release.notes()


def test_the_commands(repo, capsys):
    base = git("rev-parse", "HEAD")
    commit("feat: a")
    assert release.main(["next"]) == 0
    assert capsys.readouterr().out == "aio-v1.0.0\n"
    assert release.main(["notes"]) == 0
    assert "- a\n" in capsys.readouterr().out
    assert release.main(["titles", base, "HEAD"]) == 0
    assert release.main(["title", written("fix: b\n")]) == 0
    assert release.main(["title", written("b\n")]) == 1
    assert "feat" in capsys.readouterr().err
    assert release.main(["titles", "nothing", "HEAD"]) == 2
    git("tag", "aio-v1.0.0")
    assert release.main(["next"]) == 0
    assert capsys.readouterr().out == ""


def test_it_runs_as_a_script(repo, monkeypatch):
    commit("feat: a")
    monkeypatch.setattr(sys, "argv", ["release.py", "next"])
    with pytest.raises(SystemExit) as ended:
        runpy.run_path(str(SCRIPT), run_name="__main__")
    assert ended.value.code == 0
