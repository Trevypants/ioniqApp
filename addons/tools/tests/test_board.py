from __future__ import annotations

import json
import os
import runpy
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

import pytest

SCRIPT = Path(__file__).parents[1] / "board.py"
sys.path.insert(0, str(SCRIPT.parent))
import board  # noqa: E402

OWN = "Trevypants/ioniqApp"
GOOD = "Add a rule\n\nWhy it is there.\n\nRefs: #12\nCo-Authored-By: A <a@example.com>\n"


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
    return tmp_path


def write(name: str, text: str) -> None:
    Path(name).parent.mkdir(parents=True, exist_ok=True)
    Path(name).write_text(text)


def commit(message: str, *files: str) -> str:
    for name in files:
        write(name, "x")
        git("add", name)
    git("commit", "-q", "--allow-empty", "-m", message)
    return git("rev-parse", "HEAD")


class GitHub:
    """Answers each question with the next answer, and the last one ever after."""

    def __init__(self, *answers):
        self.answers = list(answers)
        self.asked = []

    def __call__(self, query, **variables):
        self.asked.append((query, variables))
        answer = self.answers.pop(0) if len(self.answers) > 1 else self.answers[0]
        if isinstance(answer, Exception):
            raise answer
        return answer


@pytest.fixture
def github(monkeypatch):
    def answering(*answers):
        fake = GitHub(*answers)
        monkeypatch.setattr(board, "ask", fake)
        return fake

    monkeypatch.setattr(board, "WAITS", (0.0, 0.0))
    return answering


# --- which issues a message names


@pytest.mark.parametrize(
    ("line", "named"),
    [
        ("Refs: #12", [12]),
        ("refs: #12, #13", [12, 13]),
        ("Refs: #12\nRefs: Trevypants/ioniqApp#3", [12, 3]),
    ],
)
def test_a_message_names_its_issues_in_its_last_paragraph(line, named):
    assert board.issues_named(f"Add x\n\nBody.\n\n{line}\nCo-Authored-By: A <a@b.c>\n") == named


@pytest.mark.parametrize(
    "text",
    [
        "Add x\n",
        "Add x (#12)\n",
        "Add x\n\nRefs: #12\n\nThe end.\n",
        "Add x\n\nRefs: 12\n",
        "Add x\n\nRefs: #0\n",
        "Add x\n\nRefs: #12 and more\n",
        "Add x\n\nRefs: LocalPaperAI/ioniqApp#12\n",
        "Add x\n\nCloses: #12\n",
    ],
)
def test_any_other_message_names_none(text):
    assert board.issues_named(text) == []


# --- the hook on a commit's message


def test_the_hook_takes_a_message_that_names_an_issue(repo):
    write("message", GOOD)
    assert board.main(["message", "message"]) == 0


def test_the_hook_refuses_a_message_that_names_none(repo, capsys):
    write("message", "Add x\n")
    assert board.main(["message", "message"]) == 1
    assert "Refs: #<number>" in capsys.readouterr().err


def test_the_hook_takes_the_message_of_a_merge_and_not_one_that_only_says_so(repo):
    commit("one")
    write("message", "Merge the side\n")
    assert board.main(["message", "message"]) == 1
    git("checkout", "-q", "-b", "side")
    commit("two")
    git("checkout", "-q", "main")
    commit("three")
    git("merge", "-q", "--no-commit", "--no-ff", "side")
    assert board.main(["message", "message"]) == 0


# --- the commits of a pull request


def test_commits_without_the_script_are_the_original_projects_and_need_no_issue(repo, github):
    github({})
    base = commit("one")
    assert board.main(["commits", base, commit("two")]) == 0


def test_each_other_commit_names_an_issue_that_exists(repo, github, capsys):
    fake = github({"repository": {"issue": {"number": 12}}})
    base = commit("one")
    good = commit(GOOD, board.SCRIPT)
    assert board.main(["commits", base, commit(GOOD)]) == 0
    assert len(fake.asked) == 1
    bad = commit("Forgot")
    assert board.main(["commits", base, bad]) == 1
    told = capsys.readouterr().err
    assert f"{bad[:8]} Forgot" in told and good[:8] not in told


def test_a_commit_that_names_an_issue_that_does_not_exist_is_refused(repo, github, capsys):
    github(board.BoardError("gh: Could not resolve to an Issue with the number of 12."))
    base = commit("one")
    assert board.main(["commits", base, commit(GOOD, board.SCRIPT)]) == 1
    assert "#12" in capsys.readouterr().err


def test_a_merge_commit_needs_no_issue_but_what_it_brings_does(repo, github):
    github({"repository": {"issue": {"number": 12}}})
    base = commit(GOOD, board.SCRIPT)
    git("checkout", "-q", "-b", "side")
    commit(GOOD)
    git("checkout", "-q", "main")
    git("merge", "-q", "--no-ff", "-m", "Merge the side", "side")
    assert board.main(["commits", base, "HEAD"]) == 0
    git("checkout", "-q", "side")
    commit("Forgot")
    git("checkout", "-q", "main")
    git("merge", "-q", "--no-ff", "-m", "Merge the side again", "side")
    assert board.main(["commits", base, "HEAD"]) == 1


def test_no_answer_is_an_error_and_not_a_missing_issue(repo, github, capsys):
    github(board.BoardError("gh: HTTP 502"))
    base = commit("one")
    assert board.main(["commits", base, commit(GOOD, board.SCRIPT)]) == 2
    assert board.main(["commits", "nowhere", "HEAD"]) == 2
    told = capsys.readouterr().err
    assert "502" in told and "nowhere" in told


# --- designs and plans


@pytest.mark.parametrize("line", ["Issue: #12", "**Issue:** #12"])
def test_a_document_that_names_its_issue_is_fine(repo, line):
    write("addons/one/docs/design.md", f"# One\n\n{line}\n\nText.\n")
    assert board.main(["documents"]) == 0


@pytest.mark.parametrize("text", ["# One\n\nAbout #12.\n", "# One\n" + "\n" * 30 + "Issue: #12\n"])
def test_a_document_that_does_not_name_it_at_its_head_is_refused(repo, capsys, text):
    write("addons/one/docs/plan.md", text)
    assert board.main(["documents"]) == 1
    assert "addons/one/docs/plan.md" in capsys.readouterr().err


# --- a pull request


def pull(*closes):
    nodes = [
        one and {"number": one[0], "state": one[1], "repository": {"nameWithOwner": OWN}}
        for one in closes
    ]
    return {"repository": {"pullRequest": {"closingIssuesReferences": {"nodes": nodes}}}}


def test_a_pull_request_closes_an_open_issue(repo, github, capsys):
    github(pull(None, (12, "OPEN")))
    assert board.main(["pull-request", "7"]) == 0
    github(pull((12, "CLOSED")))
    assert board.main(["pull-request", "7"]) == 1
    assert "Closes #<number>" in capsys.readouterr().err


def test_an_issue_that_github_links_a_moment_later_counts(repo, github):
    github(pull(), pull((12, "OPEN")))
    assert board.main(["pull-request", "7"]) == 0


def test_a_plan_goes_with_the_issue_that_finishes_it(repo, github, capsys):
    write("addons/one/docs/plan.md", "# One\n\nIssue: #12\n")
    write("addons/two/docs/plan.md", "# Two\n\nIssue: #13\n")
    write("addons/one/docs/design.md", "# One\n\nIssue: #12\n")
    github(pull((12, "OPEN")))
    assert board.main(["pull-request", "7"]) == 1
    told = capsys.readouterr().err
    assert "one/docs/plan.md" in told and "two" not in told and "design" not in told


def test_a_pull_request_that_is_not_shown_is_an_error(repo, github, capsys):
    github({"repository": {"pullRequest": None}})
    assert board.main(["pull-request", "7"]) == 2
    assert "pull request 7" in capsys.readouterr().err


# --- the board at a session's start


def card(number, title, column, waits_for=None, touched="2027-01-10T11:00:00Z", state="OPEN"):
    return {
        "status": column and {"name": column},
        "waits": waits_for and {"text": waits_for},
        "content": {"number": number, "title": title, "state": state, "updatedAt": touched},
    }


def page(*cards, more=None, issues=()):
    return {
        "user": {
            "projectV2": {
                "items": {
                    "pageInfo": {"hasNextPage": more is not None, "endCursor": more},
                    "nodes": list(cards),
                }
            }
        },
        "repository": {"issues": {"nodes": [{"number": n, "title": f"Issue {n}"} for n in issues]}},
    }


@pytest.fixture
def shown(github, monkeypatch, capsys):
    monkeypatch.setattr(board, "now", lambda: datetime(2027, 1, 10, 12, tzinfo=timezone.utc))

    def showing(*answers):
        github(*answers)
        assert board.main(["show"]) == 0
        return capsys.readouterr().out

    return showing


def test_the_board_is_shown_by_column(shown):
    told = shown(
        page(card(1, "Under way", "In progress"), more="next"),
        page(
            card(2, "Look at\nthe logs", "Waiting", "the owner, at the car"),
            card(3, "Later", "Backlog"),
            card(4, "Closed", "In progress", state="CLOSED"),
            {"status": None, "waits": None, "content": {}},
        ),
    )
    assert "In progress\n- #1 Under way\n\nReview\n- nothing\n" in told
    assert "Waiting\n- #2 Look at the logs (waits for the owner, at the car)\n" in told
    assert "1 in Backlog" in told
    assert "Later" not in told and "Closed" not in told and "put right" not in told
    assert board.BOARD_URL in told


def test_what_is_wrong_with_the_board_is_said(shown):
    old = "2027-01-05T11:00:00Z"
    told = shown(
        page(
            *[card(n, "Busy", "In progress", touched=old) for n in range(1, 5)],
            card(5, "Lost", None),
            issues=(1, 9),
        )
    )
    assert "#1 Busy (no update for 5 days)" in told
    assert "#9 Issue 9 (not on the board)" in told
    assert "#5 Lost (in no column)" in told
    assert "4 cards are in progress; three at most" in told
    assert "#1 Issue 1" not in told


def test_a_long_column_and_a_long_title_are_cut(shown):
    told = shown(page(*[card(n, "x" * 200, "Ready") for n in range(1, 13)]))
    assert "- … and 2 more" in told and "x" * 90 not in told


@pytest.mark.parametrize("answer", [board.BoardError("not signed in"), {"user": None}])
def test_a_board_that_cannot_be_read_never_stops_a_session(shown, answer):
    told = shown(answer)
    assert "could not be read" in told and board.BOARD_URL in told


# --- moving a card

PLACES = {
    "user": {
        "projectV2": {
            "id": "P",
            "field": {"id": "F", "options": [{"id": "w", "name": "Waiting"}, {"id": "d", "name": "Done"}]},
            "waits": {"id": "W"},
        }
    },
    "repository": {"issue": {"id": "I", "title": "Title"}},
}
ADDED = {"addProjectV2ItemById": {"item": {"id": "C"}}}


def test_a_card_is_moved_and_no_longer_waits(github, capsys):
    fake = github(PLACES, ADDED, {})
    assert board.main(["move", "#12", "done"]) == 0
    assert fake.asked[0][1]["number"] == 12
    assert fake.asked[2][1]["option"] == "d"
    assert "clearProjectV2ItemFieldValue" in fake.asked[3][0]
    assert capsys.readouterr().out == "#12 Title: Done\n"


def test_a_waiting_card_says_on_whom(github, capsys):
    fake = github(PLACES, ADDED, {})
    assert board.main(["move", "12", "Waiting", "--on", "the owner"]) == 0
    assert fake.asked[3][1]["text"] == "the owner"
    assert "waits for the owner" in capsys.readouterr().out
    assert board.main(["move", "12", "waiting"]) == 2
    assert "--on" in capsys.readouterr().err


@pytest.mark.parametrize(
    ("answer", "name", "column", "told"),
    [
        (PLACES, "twelve", "Done", "like #12"),
        (PLACES, "12", "Nowhere", "Waiting, Done"),
        ({**PLACES, "repository": {"issue": None}}, "12", "Done", "no issue #12"),
    ],
)
def test_a_card_that_cannot_be_moved_is_an_error(github, capsys, answer, name, column, told):
    github(answer)
    assert board.main(["move", name, column]) == 2
    assert told in capsys.readouterr().err


# --- asking GitHub


def gh(tmp_path, monkeypatch, body):
    program = tmp_path / "gh"
    program.write_text(f"#!/bin/sh\n{body}\n")
    program.chmod(0o755)
    monkeypatch.setenv("PATH", f"{tmp_path}{os.pathsep}{os.environ['PATH']}")


def test_a_question_goes_to_gh_with_its_variables(tmp_path, monkeypatch):
    gh(tmp_path, monkeypatch, f"cat > {tmp_path}/asked; echo '{{\"data\": {{\"a\": 1}}}}'")
    assert board.ask("query", number=7) == {"a": 1}
    assert json.loads((tmp_path / "asked").read_text()) == {"query": "query", "variables": {"number": 7}}


@pytest.mark.parametrize(
    ("body", "told"),
    [("echo 'HTTP 502' >&2; exit 1", "HTTP 502"), ("exit 3", "3"), ("echo nonsense", "nonsense")],
)
def test_gh_without_a_good_answer_is_an_error(tmp_path, monkeypatch, body, told):
    gh(tmp_path, monkeypatch, body)
    with pytest.raises(board.BoardError, match=told):
        board.ask("query")


def test_a_missing_program_is_an_error():
    with pytest.raises(board.BoardError, match="no-such-program"):
        board.run("no-such-program")


def test_the_time_is_told_with_its_zone():
    assert board.now().tzinfo is timezone.utc


def test_it_runs_as_a_program(repo, monkeypatch, capsys):
    write("message", "Add x\n")
    monkeypatch.setattr(sys, "argv", ["board.py", "message", "message"])
    with pytest.raises(SystemExit, match="1"):
        runpy.run_path(str(SCRIPT), run_name="__main__")
    assert "names no issue" in capsys.readouterr().err
