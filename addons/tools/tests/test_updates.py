from __future__ import annotations

import json
import os
import runpy
import subprocess
import sys
from pathlib import Path

import pytest

SCRIPT = Path(__file__).parents[1] / "updates.py"
sys.path.insert(0, str(SCRIPT.parent))
import updates  # noqa: E402

OFFICIAL = "LocalPaperAI/addioCable-HyundaiCarplay"
FORK = "Trevypants/addioCable-HyundaiCarplay"
HOME = "Trevypants/ioniqApp"
PIN = "# a comment\nIONIQAPP_VERSION={}\nIONIQAPP_REF={}\n"


def git(*args: str, at: Path | None = None) -> str:
    done = subprocess.run(["git", *args], cwd=at, capture_output=True, text=True, check=True)
    return done.stdout.strip()


def commit(at: Path, name: str, text: str, message: str) -> str:
    (at / name).write_text(text)
    git("add", ".", at=at)
    git("commit", "-q", "-m", message, at=at)
    return git("rev-parse", "HEAD", at=at)


class GitHub:
    """Stands in for `gh`: answers by the first words of a call, and remembers every call."""

    def __init__(self, **answers):
        self.answers = {
            "release view": "v1.2.0\n",
            "pr list": "[]",
            "issue list": "[]",
            "issue create": f"https://github.com/{HOME}/issues/41\n",
            "pr create": "https://github.com/x/y/pull/42\n",
            "pr merge": "",
        } | {name.replace("_", " "): answer for name, answer in answers.items()}
        self.calls = []

    def __call__(self, *args, stdin=None):
        self.calls.append((args, stdin))
        if args[0] == "api":
            return self.answers["compare" if "/compare/" in args[1] else "pin"]
        return self.answers[" ".join(args[:2])]

    def made(self, what: str) -> list:
        return [(args, stdin) for args, stdin in self.calls if " ".join(args[:2]) == what]


@pytest.fixture
def world(tmp_path, monkeypatch):
    """The two addioCable repositories and ours, on this computer in place of GitHub."""
    for name in [one for one in os.environ if one.startswith("GIT_")]:
        monkeypatch.delenv(name)
    hub = tmp_path / "hub"
    config = tmp_path / "gitconfig"
    config.write_text(
        f'[url "{hub}/"]\n\tinsteadOf = https://github.com/\n'
        "[user]\n\tname = Test\n\temail = test@example.com\n[init]\n\tdefaultBranch = main\n"
    )
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", str(config))
    official = hub / f"{OFFICIAL}.git"
    official.mkdir(parents=True)
    git("init", "-q", at=official)
    commit(official, "a", "1\n", "one")
    git("tag", "v1.1.0", at=official)

    fork = hub / f"{FORK}.git"
    git("clone", "-q", str(official), str(fork))
    git("switch", "-q", "-c", "car", at=fork)
    commit(fork, "ours", "1\n", "fix(ev): ours")
    git("tag", "car-v1.1.0-1", at=fork)

    commit(official, "b", "1\n", "two")
    git("tag", "v1.2.0", at=official)
    return tmp_path


@pytest.fixture
def cable(world, monkeypatch):
    git("clone", "-q", f"https://github.com/{FORK}.git", str(world / "cable"))
    monkeypatch.chdir(world / "cable")
    return world / "hub"


@pytest.fixture
def ours(world, monkeypatch):
    """Our repository, with a zip that is built from car-v1.1.0-1."""
    home = world / "hub" / f"{HOME}.git"
    home.mkdir(parents=True)
    git("init", "-q", at=home)
    (home / "addons").mkdir()
    old = git("rev-parse", "car-v1.1.0-1", at=world / "hub" / f"{FORK}.git")
    text = (
        f"# About\nADDIOCABLE_REPOSITORY={FORK}\nADDIOCABLE_VERSION=car-v1.1.0-1\nADDIOCABLE_COMMIT={old}\n"
        f"IONIQ_TOOLS_REPOSITORY=LocalPaperAI/ioniqApp\nIONIQ_TOOLS_VERSION=v2.0.0\nIONIQ_TOOLS_COMMIT={'a' * 40}\n"
    )
    commit(home, "addons/bundle.env", text, "bundle")
    git("clone", "-q", str(home), str(world / "ours"))
    monkeypatch.chdir(world / "ours")
    return world / "hub"


def use(monkeypatch, **answers) -> GitHub:
    hub = GitHub(**answers)
    monkeypatch.setattr(updates, "gh", hub)
    return hub


def release_car(hub: Path, tag: str) -> str:
    made = commit(hub / f"{FORK}.git", "more", tag, f"for {tag}")
    git("tag", tag, at=hub / f"{FORK}.git")
    return made


# --- addioCable


def test_a_new_official_version_becomes_a_pull_request(cable, monkeypatch):
    hub = use(monkeypatch)
    assert updates.update_addiocable("") == "Opened https://github.com/x/y/pull/42"
    fork = cable / f"{FORK}.git"
    assert git("show", "update-v1.2.0:b", at=fork) == "1"
    assert git("show", "update-v1.2.0:ours", at=fork) == "1"
    assert git("rev-list", "--merges", "--count", "car..update-v1.2.0", at=fork) == "1"
    ((args, body),) = hub.made("pr create")
    assert args[args.index("-R") + 1] == FORK
    assert args[args.index("--base") + 1] == "car"
    assert args[args.index("--head") + 1] == "update-v1.2.0"
    assert f"https://github.com/{OFFICIAL}/compare/v1.1.0...v1.2.0" in body
    assert not hub.made("pr merge")


def test_nothing_newer(cable, monkeypatch):
    hub = use(monkeypatch, release_view="v1.1.0\n")
    assert updates.update_addiocable("") == "Our addioCable holds v1.1.0 already"
    assert not hub.made("pr create")


def test_a_version_that_was_asked_for(cable, monkeypatch):
    git("tag", "v1.3.0-beta2", at=cable / f"{OFFICIAL}.git")
    hub = use(monkeypatch)
    assert updates.update_addiocable("v1.3.0-beta2").startswith("Opened")
    assert not hub.made("release view")


@pytest.mark.parametrize("version", ["1.2.0", "v1.2", "v1.2.0;x", "--help", "car-v1.1.0-1"])
def test_something_that_is_no_version(cable, monkeypatch, version):
    use(monkeypatch)
    with pytest.raises(updates.board.BoardError, match="no version"):
        updates.update_addiocable(version)


@pytest.mark.parametrize("state", ["OPEN", "CLOSED", "MERGED"])
def test_a_version_is_offered_once(cable, monkeypatch, state):
    offered = [{"number": 7, "headRefName": "update-v1.2.0", "state": state}]
    hub = use(monkeypatch, pr_list=json.dumps(offered))
    assert updates.update_addiocable("") == "update-v1.2.0 was offered before, in pull request 7"
    assert not hub.made("pr create")


def test_one_update_at_a_time(cable, monkeypatch):
    others = [
        {"number": 5, "headRefName": "update-v1.1.5", "state": "CLOSED"},
        {"number": 6, "headRefName": "a-change", "state": "OPEN"},
    ]
    use(monkeypatch, pr_list=json.dumps(others))
    assert updates.offered_before(FORK, "update-v1.2.0") is None
    others.append({"number": 7, "headRefName": "update-v1.1.9", "state": "OPEN"})
    use(monkeypatch, pr_list=json.dumps(others))
    assert updates.update_addiocable("") == "Pull request 7 comes first"


def test_a_conflict_becomes_an_issue_once(cable, monkeypatch):
    commit(cable / f"{OFFICIAL}.git", "ours", "theirs\n", "the same file")
    git("tag", "v1.3.0", at=cable / f"{OFFICIAL}.git")
    hub = use(monkeypatch, release_view="v1.3.0\n")
    assert updates.update_addiocable("") == "v1.3.0 conflicts with our changes: issue 41"
    ((args, body),) = hub.made("issue create")
    title = args[args.index("--title") + 1]
    assert args[args.index("-R") + 1] == HOME
    assert "- `ours`" in body
    assert not hub.made("pr create")
    assert git("status", "--short") == ""

    git("switch", "-q", "car")
    git("branch", "-D", "update-v1.3.0")
    hub = use(monkeypatch, release_view="v1.3.0\n", issue_list=json.dumps([{"number": 8, "title": "x"}, {"number": 9, "title": title}]))
    assert updates.update_addiocable("").endswith("issue 9")
    assert not hub.made("issue create")


# --- the zip


def test_an_official_update_of_the_zip_waits_for_the_owner(ours, monkeypatch):
    made = release_car(ours, "car-v1.2.0-1")
    hub = use(monkeypatch, pin=PIN.format("v2.1.0", "b" * 40))
    assert updates.update_bundle() == "Opened https://github.com/x/y/pull/42"
    home = ours / f"{HOME}.git"
    text = git("show", "update-car-v1.2.0-1:addons/bundle.env", at=home)
    assert text.splitlines() == [
        "# About",
        f"ADDIOCABLE_REPOSITORY={FORK}",
        "ADDIOCABLE_VERSION=car-v1.2.0-1",
        f"ADDIOCABLE_COMMIT={made}",
        "IONIQ_TOOLS_REPOSITORY=LocalPaperAI/ioniqApp",
        "IONIQ_TOOLS_VERSION=v2.1.0",
        f"IONIQ_TOOLS_COMMIT={'b' * 40}",
    ]
    message = git("log", "-1", "--format=%B", "update-car-v1.2.0-1", at=home)
    assert message.splitlines()[0] == "feat: addioCable v1.2.0 and IONIQ Tools v2.1.0"
    assert message.splitlines()[-1] == "Refs: #41"
    ((args, body),) = hub.made("pr create")
    assert args[args.index("--base") + 1] == "main"
    assert "Closes #41" in body
    assert "https://github.com/LocalPaperAI/ioniqApp/compare/v2.0.0...v2.1.0" in body
    assert not hub.made("pr merge")


def test_our_own_change_merges_by_itself(ours, monkeypatch):
    release_car(ours, "car-v1.1.0-9")
    release_car(ours, "car-v1.1.0-10")
    titles = ["docs: a", "fix(ev): b", "feat(maps): c", "Merge pull request", "fix: d"]
    messages = json.dumps([f"{one}\n\nRefs: x" for one in titles])
    hub = use(monkeypatch, pin=PIN.format("v2.0.0", "a" * 40), compare=messages)
    updates.update_bundle()
    home = ours / f"{HOME}.git"
    assert git("log", "-1", "--format=%s", "update-car-v1.1.0-10", at=home) == "feat(maps): c"
    ((args, _),) = hub.made("pr merge")
    assert "--auto" in args and "--merge" in args and "https://github.com/x/y/pull/42" in args


@pytest.mark.parametrize(
    ("messages", "want"),
    [(["fix: a", "feat: b", "perf!: c"], "perf!: c"), (["fix: a", "fix: b"], "fix: a"), (["ci: a", "Merge x"], None), ([], None)],
)
def test_the_strongest_change_names_the_update(monkeypatch, messages, want):
    use(monkeypatch, compare=json.dumps(messages))
    assert updates.strongest_change(FORK, "a", "b") == want


def test_a_change_that_is_not_in_the_zip(ours, monkeypatch):
    release_car(ours, "car-v1.1.0-2")
    hub = use(monkeypatch, pin=PIN.format("v2.0.0", "a" * 40), compare='["ci: a"]')
    assert updates.update_bundle() == "car-v1.1.0-2 changes nothing in the zip"
    assert not hub.made("issue create")


def test_another_ioniq_tools_alone_waits_for_the_owner(ours, monkeypatch):
    release_car(ours, "car-v1.1.0-2")
    hub = use(monkeypatch, pin=PIN.format("v2.0.1", "b" * 40))
    assert updates.update_bundle().startswith("Opened")
    assert not hub.made("pr merge")


def test_the_zip_is_up_to_date_or_offered(ours, monkeypatch):
    use(monkeypatch)
    assert updates.update_bundle() == "The zip holds car-v1.1.0-1 already"
    release_car(ours, "car-v1.2.0-1")
    use(monkeypatch, pr_list=json.dumps([{"number": 7, "headRefName": "update-car-v1.2.0-1", "state": "CLOSED"}]))
    assert updates.update_bundle() == "update-car-v1.2.0-1 was offered before, in pull request 7"


@pytest.mark.parametrize("pin", ["", PIN.format("v2.0.0", "main"), PIN.format("$(x)", "a" * 40)])
def test_a_pin_that_is_none(ours, monkeypatch, pin):
    release_car(ours, "car-v1.2.0-1")
    use(monkeypatch, pin=pin)
    with pytest.raises(updates.board.BoardError, match="ioniqapp.env"):
        updates.update_bundle()


def test_a_fork_without_a_version_of_ours(ours, monkeypatch):
    git("tag", "-d", "car-v1.1.0-1", at=ours / f"{FORK}.git")
    use(monkeypatch)
    with pytest.raises(updates.board.BoardError, match="no version of ours"):
        updates.update_bundle()


# --- the script


def test_gh_is_called(monkeypatch):
    asked = []
    monkeypatch.setattr(updates.board, "run", lambda *args, stdin=None: asked.append((args, stdin)) or "answer")
    assert updates.gh("pr", "list", stdin="text") == "answer"
    assert asked == [(("gh", "pr", "list"), "text")]


def test_the_commands(monkeypatch, capsys):
    monkeypatch.setattr(updates, "update_addiocable", lambda version: f"cable {version}")
    monkeypatch.setattr(updates, "update_bundle", lambda: "bundle")
    assert updates.main(["addiocable"]) == 0
    assert updates.main(["addiocable", "v1.2.0"]) == 0
    assert updates.main(["bundle"]) == 0
    assert capsys.readouterr().out == "cable \ncable v1.2.0\nbundle\n"

    def fails():
        raise updates.board.BoardError("no answer")

    monkeypatch.setattr(updates, "update_bundle", fails)
    assert updates.main(["bundle"]) == 2
    assert "no answer" in capsys.readouterr().err


def test_it_runs_as_a_script(monkeypatch):
    monkeypatch.setattr(sys, "argv", ["updates.py", "nothing"])
    with pytest.raises(SystemExit) as ended:
        runpy.run_path(str(SCRIPT), run_name="__main__")
    assert ended.value.code == 2
