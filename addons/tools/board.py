"""The project board: shows it, moves its cards, and holds commits, pull requests and documents to it.

Usage: board.py show                           what is being done and what waits, for a session's start
       board.py move <number> <column> [--on <whom or what>]
                                               put an issue on the board, or move it there
       board.py message <file>                 a commit's message names its issue (commit-msg hook)
       board.py commits <base> <head>          so does each commit of a pull request
       board.py documents                      so does each design and plan of an add-on
       board.py pull-request <number>          it closes an open issue, and that issue's plan is gone

Exit 0 = fine, 1 = a rule is broken, 2 = usage error, or GitHub or git did not answer.
`show` always exits 0: a board that cannot be read must not keep a session from starting.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

OWNER = "Trevypants"
REPOSITORY = f"{OWNER}/ioniqApp"
BOARD_NUMBER = 4
BOARD_URL = f"https://github.com/users/{OWNER}/projects/{BOARD_NUMBER}"
SCRIPT = "addons/tools/board.py"

ISSUE = rf"(?:{REPOSITORY})?#([1-9]\d*)"
ISSUES_RE = re.compile(rf"{ISSUE}(?:, *{ISSUE})*")
DOCUMENT_ISSUE_RE = re.compile(rf"^\**Issue:\** +{ISSUE}\s*$", re.MULTILINE)
CARD_RE = re.compile(r"#?([1-9]\d*)")
# How many lines of a document are its head, where the issue is named.
HEAD_LINES = 15

WAITING = "Waiting"
IN_PROGRESS = "In progress"
SHOWN = (IN_PROGRESS, "Review", WAITING, "Ready")
MOST_CARDS = 10
MOST_IN_PROGRESS = 3
LONGEST_TITLE = 80
STALE_AFTER = timedelta(days=3)

LONGEST_CALL = 20.0
# GitHub links the issues of a new pull request a moment after it is opened.
WAITS = (5.0, 15.0)

HOW_TO_NAME = (
    "Name the issue this belongs to in the last paragraph, as `Refs: #<number>`. "
    f"The board: {BOARD_URL}"
)


class BoardError(Exception):
    """GitHub or git did not answer, or not with what was asked."""


def now() -> datetime:
    return datetime.now(timezone.utc)


def one_line(text: str) -> str:
    line = " ".join(text.split())
    return line if len(line) <= LONGEST_TITLE else line[: LONGEST_TITLE - 1] + "…"


def run(*command: str, stdin: str | None = None) -> str:
    try:
        done = subprocess.run(
            command, input=stdin, capture_output=True, text=True, timeout=LONGEST_CALL
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise BoardError(f"{command[0]}: {error}") from error
    if done.returncode != 0:
        raise BoardError(f"{command[0]}: {done.stderr.strip() or done.returncode}")
    return done.stdout


def ask(query: str, **variables: str | int | None) -> dict:
    question = json.dumps({"query": query, "variables": variables})
    answer = run("gh", "api", "graphql", "--input", "-", stdin=question)
    try:
        return json.loads(answer)["data"]
    except (ValueError, KeyError, TypeError) as error:
        raise BoardError(f"gh: an answer that is not one: {answer[:200]}") from error


# --- commits


def issues_named(message: str) -> list[int]:
    """The issues that a message's `Refs:` trailers name."""
    named: list[int] = []
    for line in run("git", "interpret-trailers", "--parse", stdin=message).splitlines():
        key, _, value = line.partition(":")
        if key.lower() == "refs" and ISSUES_RE.fullmatch(value.strip()):
            named += [int(number) for number in re.findall(ISSUE, value)]
    return named


def is_merging() -> bool:
    try:
        run("git", "rev-parse", "--quiet", "--verify", "MERGE_HEAD")
    except BoardError:
        return False
    return True


def check_message(file: str) -> list[str]:
    if is_merging() or issues_named(Path(file).read_text(encoding="utf-8")):
        return []
    return [f"The commit names no issue. {HOW_TO_NAME}"]


def has_the_rule(commit: str) -> bool:
    """Whether the commit holds this script; the original project's commits do not."""
    return bool(run("git", "ls-tree", "--name-only", commit, "--", f":/{SCRIPT}"))


NAMED = """
query($owner: String!, $repo: String!, $number: Int!) {
  repository(owner: $owner, name: $repo) { issue(number: $number) { number } }
}"""


def at_home() -> dict[str, str]:
    owner, repo = REPOSITORY.split("/")
    return {"owner": owner, "repo": repo}


def is_there(number: int) -> bool:
    """Whether there is an issue of that number; a pull request is none."""
    try:
        ask(NAMED, **at_home(), number=number)
    except BoardError as error:
        if "Could not resolve to an Issue" in str(error):
            return False
        raise
    return True


def check_commits(base: str, head: str) -> list[str]:
    broken: list[str] = []
    naming: dict[int, str] = {}
    for commit in run("git", "rev-list", "--no-merges", f"{base}..{head}").splitlines():
        if not has_the_rule(commit):
            continue
        told = run("git", "show", "-s", "--format=%h %s", "--abbrev=8", commit).strip()
        named = issues_named(run("git", "show", "-s", "--format=%B", commit))
        if not named:
            broken.append(f"Names no issue: {told}")
        for number in named:
            naming.setdefault(number, told)
    broken += [
        f"Names #{number}, which is no issue: {told}"
        for number, told in naming.items()
        if not is_there(number)
    ]
    return broken + ([HOW_TO_NAME] if broken else [])


# --- documents


def issue_of(document: Path) -> int | None:
    head = "\n".join(document.read_text(encoding="utf-8").splitlines()[:HEAD_LINES])
    found = DOCUMENT_ISSUE_RE.search(head)
    return int(found.group(1)) if found else None


def check_documents() -> list[str]:
    return [
        f"{one}: names no issue. Write `Issue: #<number>` below its title"
        for one in sorted(Path("addons").glob("*/docs/*.md"))
        if issue_of(one) is None
    ]


# --- pull requests

PULL_REQUEST = """
query($owner: String!, $repo: String!, $number: Int!) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      closingIssuesReferences(first: 100) {
        nodes { number state repository { nameWithOwner } }
      }
    }
  }
}"""


def open_issues_closed_by(number: int) -> set[int]:
    answer = ask(PULL_REQUEST, **at_home(), number=number)
    try:
        closes = answer["repository"]["pullRequest"]["closingIssuesReferences"]["nodes"]
    except (KeyError, TypeError) as error:
        raise BoardError(f"GitHub shows no pull request {number}") from error
    # Nothing stands for an issue that the token may not read.
    return {
        one["number"]
        for one in closes
        if one and one["state"] == "OPEN" and one["repository"]["nameWithOwner"] == REPOSITORY
    }


def check_pull_request(number: int) -> list[str]:
    closed = open_issues_closed_by(number)
    for wait in WAITS:
        if closed:
            break
        time.sleep(wait)
        closed = open_issues_closed_by(number)
    if not closed:
        return [
            "The pull request closes no open issue. Write `Closes #<number>` in its description "
            f"for each issue it finishes. The board: {BOARD_URL}"
        ]
    return [
        f"{plan}: goes with #{issue_of(plan)}, which this pull request closes"
        for plan in sorted(Path("addons").glob("*/docs/plan.md"))
        if issue_of(plan) in closed
    ]


# --- the board

BOARD = """
query($owner: String!, $repo: String!, $board: Int!, $after: String) {
  user(login: $owner) {
    projectV2(number: $board) {
      items(first: 100, after: $after) {
        pageInfo { hasNextPage endCursor }
        nodes {
          status: fieldValueByName(name: "Status") {
            ... on ProjectV2ItemFieldSingleSelectValue { name }
          }
          waits: fieldValueByName(name: "Waits for") {
            ... on ProjectV2ItemFieldTextValue { text }
          }
          content { ... on Issue { number title state updatedAt } }
        }
      }
    }
  }
  repository(owner: $owner, name: $repo) {
    issues(first: 100, states: OPEN) { nodes { number title } }
  }
}"""


def read_board() -> tuple[list[dict], dict[int, str]]:
    """The cards of open issues, and the title of every open issue."""
    cards: list[dict] = []
    after = None
    while True:
        answer = ask(BOARD, **at_home(), board=BOARD_NUMBER, after=after)
        try:
            items = answer["user"]["projectV2"]["items"]
            issues = answer["repository"]["issues"]["nodes"]
        except (KeyError, TypeError) as error:
            raise BoardError("GitHub shows no such board") from error
        for item in items["nodes"]:
            if (item["content"] or {}).get("state") == "OPEN":
                cards.append(
                    {
                        **item["content"],
                        "column": (item["status"] or {}).get("name"),
                        "waits": (item["waits"] or {}).get("text"),
                    }
                )
        if not items["pageInfo"]["hasNextPage"]:
            return cards, {one["number"]: one["title"] for one in issues}
        after = items["pageInfo"]["endCursor"]


def at_most(lines: list[str]) -> list[str]:
    shown = [f"- {line}" for line in lines[:MOST_CARDS]]
    if len(lines) > MOST_CARDS:
        shown.append(f"- … and {len(lines) - MOST_CARDS} more")
    return shown


def line_of(card: dict) -> str:
    line = f"#{card['number']} {one_line(card['title'])}"
    if card["waits"]:
        line += f" (waits for {one_line(card['waits'])})"
    age = now() - datetime.fromisoformat(card["updatedAt"].replace("Z", "+00:00"))
    if card["column"] == IN_PROGRESS and age >= STALE_AFTER:
        line += f" (no update for {age.days} days)"
    return line


def to_be_put_right(cards: list[dict], issues: dict[int, str]) -> list[str]:
    known = {card["number"] for card in cards}
    lines = [
        f"#{number} {one_line(title)} (not on the board)"
        for number, title in issues.items()
        if number not in known
    ]
    lines += [
        f"#{card['number']} {one_line(card['title'])} (in no column)"
        for card in cards
        if not card["column"]
    ]
    busy = sum(card["column"] == IN_PROGRESS for card in cards)
    if busy > MOST_IN_PROGRESS:
        lines.append(f"{busy} cards are in progress; three at most")
    return lines


def text_of(cards: list[dict], issues: dict[int, str]) -> str:
    lines = [f"The project board, {BOARD_URL}, is where the work is tracked."]
    for column in SHOWN:
        held = [line_of(card) for card in cards if card["column"] == column]
        lines += ["", column, *(at_most(held) or ["- nothing"])]
    backlog = sum(card["column"] == "Backlog" for card in cards)
    lines += ["", f"Not listed: {backlog} in Backlog."]
    if wrong := to_be_put_right(cards, issues):
        lines += ["", "To be put right", *at_most(wrong)]
    lines += [
        "",
        "Before you start work, find or file its issue and move it: "
        f'`python3 {SCRIPT} move <number> "{IN_PROGRESS}"`. .claude/CLAUDE.md has the rules.',
    ]
    return "\n".join(lines)


def show() -> None:
    try:
        print(text_of(*read_board()))
    except BoardError as error:
        print(
            f"The project board, {BOARD_URL}, is where the work is tracked. It could not be read: "
            f"{one_line(str(error))}\nIt needs `gh`, signed in with the scope of project boards: "
            "`gh auth refresh -s project`. Tell the owner, and read the open issues until then."
        )


PLACES = """
query($owner: String!, $repo: String!, $board: Int!, $number: Int!) {
  user(login: $owner) {
    projectV2(number: $board) {
      id
      field(name: "Status") { ... on ProjectV2SingleSelectField { id options { id name } } }
      waits: field(name: "Waits for") { ... on ProjectV2FieldCommon { id } }
    }
  }
  repository(owner: $owner, name: $repo) { issue(number: $number) { id title } }
}"""

ADD = """
mutation($project: ID!, $issue: ID!) {
  addProjectV2ItemById(input: {projectId: $project, contentId: $issue}) { item { id } }
}"""

MOVE = """
mutation($project: ID!, $card: ID!, $field: ID!, $option: String!) {
  updateProjectV2ItemFieldValue(input: {
    projectId: $project, itemId: $card, fieldId: $field, value: {singleSelectOptionId: $option}
  }) { projectV2Item { id } }
}"""

TELL = """
mutation($project: ID!, $card: ID!, $field: ID!, $text: String!) {
  updateProjectV2ItemFieldValue(input: {
    projectId: $project, itemId: $card, fieldId: $field, value: {text: $text}
  }) { projectV2Item { id } }
}"""

CLEAR = """
mutation($project: ID!, $card: ID!, $field: ID!) {
  clearProjectV2ItemFieldValue(input: {projectId: $project, itemId: $card, fieldId: $field}) {
    projectV2Item { id }
  }
}"""


def move(card: str, column: str, waits_for: str) -> str:
    named = CARD_RE.fullmatch(card)
    if named is None:
        raise BoardError(f"{card}: a card is named like #12")
    number = int(named.group(1))
    if column.lower() == WAITING.lower() and not waits_for:
        raise BoardError(f"#{number}: say on whom or what it waits, with --on")
    places = ask(PLACES, **at_home(), board=BOARD_NUMBER, number=number)
    try:
        project, issue = places["user"]["projectV2"], places["repository"]["issue"]
        options = {one["name"]: one["id"] for one in project["field"]["options"]}
        title, issue_id = issue["title"], issue["id"]
    except (KeyError, TypeError) as error:
        raise BoardError(f"GitHub shows no issue #{number}, or no such board") from error
    name = next((one for one in options if one.lower() == column.lower()), None)
    if name is None:
        raise BoardError(f"{column}: the columns are {', '.join(options)}")
    added = ask(ADD, project=project["id"], issue=issue_id)
    at = {"project": project["id"], "card": added["addProjectV2ItemById"]["item"]["id"]}
    ask(MOVE, **at, field=project["field"]["id"], option=options[name])
    if waits_for:
        ask(TELL, **at, field=project["waits"]["id"], text=waits_for)
    else:
        ask(CLEAR, **at, field=project["waits"]["id"])
    told = f", waits for {waits_for}" if waits_for else ""
    return f"#{number} {one_line(title)}: {name}{told}"


def parsed(arguments: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(prog="board.py", description="The project board and its rules")
    does = parser.add_subparsers(dest="does", required=True)
    does.add_parser("show")
    moves = does.add_parser("move")
    moves.add_argument("card")
    moves.add_argument("column")
    moves.add_argument("--on", default="", help="whom or what it waits for")
    does.add_parser("message").add_argument("file")
    commits = does.add_parser("commits")
    commits.add_argument("base")
    commits.add_argument("head")
    does.add_parser("documents")
    does.add_parser("pull-request").add_argument("number", type=int)
    return parser.parse_args(arguments)


def main(arguments: list[str] | None = None) -> int:
    given = parsed(arguments)
    broken: list[str] = []
    try:
        if given.does == "show":
            show()
        elif given.does == "move":
            print(move(given.card, given.column, given.on))
        elif given.does == "message":
            broken = check_message(given.file)
        elif given.does == "commits":
            broken = check_commits(given.base, given.head)
        elif given.does == "documents":
            broken = check_documents()
        else:
            broken = check_pull_request(given.number)
    except BoardError as error:
        print(f"❌ {error}", file=sys.stderr)
        return 2
    for one in broken:
        print(f"❌ {one}", file=sys.stderr)
    return 1 if broken else 0


if __name__ == "__main__":
    sys.exit(main())
