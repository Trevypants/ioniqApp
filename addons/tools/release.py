"""Versions of the zip: they follow from the commits, and the newest tag is the last one.

Usage: release.py title <file>            a commit's title starts with a known word (commit-msg hook)
       release.py titles <base> <head>    so does each commit of ours in a pull request
       release.py next                    the tag of the next version, or nothing without a change to the zip
       release.py notes                   what is new in it, and what it is made of

Exit 0 = fine, 1 = a rule is broken, 2 = usage error, or git did not answer.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

import board

SCRIPT = "addons/tools/release.py"
BUNDLE = Path("addons/bundle.env")
FIRST = (1, 0, 0)

NEW = ("feat",)
FIXED = ("fix", "perf", "revert")
SILENT = ("build", "chore", "ci", "docs", "refactor", "style", "test")
TITLE_RE = re.compile(rf"({'|'.join(NEW + FIXED + SILENT)})(?:\([^()]+\))?(!?): (\S.*)")
TAG_RE = re.compile(r"aio-v(\d+)\.(\d+)\.(\d+)")

HOW_TO_START = (
    "Start the title with what it is, such as `feat: a tile` or `fix(maps): the range`. "
    f"These make a new version: {', '.join(NEW + FIXED)}. These do not: {', '.join(SILENT)}."
)


def check_title(file: str) -> list[str]:
    title = Path(file).read_text(encoding="utf-8").partition("\n")[0]
    if TITLE_RE.fullmatch(title) or board.is_merging():
        return []
    return [f"The title does not say what kind of change it is. {HOW_TO_START}"]


def our_titles(commits: str) -> list[str]:
    """The titles of our own commits, newest first. The original project's do not hold this script."""
    return [
        board.run("git", "show", "-s", "--format=%s", commit).strip()
        for commit in board.run("git", "rev-list", "--no-merges", commits).splitlines()
        if board.run("git", "ls-tree", "--name-only", commit, "--", f":/{SCRIPT}")
    ]


def check_titles(base: str, head: str) -> list[str]:
    titles = our_titles(f"{base}..{head}")
    broken = [f"Not known what kind of change it is: {one}" for one in titles if not TITLE_RE.fullmatch(one)]
    return broken + ([HOW_TO_START] if broken else [])


def last_version() -> tuple[int, ...] | None:
    tags = board.run("git", "tag", "--merged", "HEAD").splitlines()
    versions = [tuple(map(int, found.groups())) for tag in tags if (found := TAG_RE.fullmatch(tag))]
    return max(versions, default=None)


def named(version: tuple[int, ...]) -> str:
    return "aio-v" + ".".join(map(str, version))


def changes() -> list[tuple[str, bool, str]]:
    """Word, whether it breaks something, and text of each of our changes since the last version."""
    last = last_version()
    found = map(TITLE_RE.fullmatch, our_titles(f"{named(last)}..HEAD" if last else "HEAD"))
    return [(one[1], bool(one[2]), one[3]) for one in found if one and one[1] not in SILENT]


def next_release() -> str | None:
    made = changes()
    if not made:
        return None
    last = last_version()
    if last is None:
        return named(FIRST)
    major, minor, patch = last
    if any(breaks for _, breaks, _ in made):
        return named((major + 1, 0, 0))
    if any(word in NEW for word, _, _ in made):
        return named((major, minor + 1, 0))
    return named((major, minor, patch + 1))


def inside(key: str) -> str:
    for line in BUNDLE.read_text(encoding="utf-8").splitlines():
        if line.startswith(f"{key}="):
            return line.partition("=")[2]
    raise board.BoardError(f"{BUNDLE}: no {key}")


def notes() -> str:
    made = changes()
    parts = []
    for heading, words in (("New", NEW), ("Fixed", FIXED)):
        lines = [f"- {text}{' (needs attention)' if breaks else ''}" for word, breaks, text in made if word in words]
        if lines:
            parts.append(f"## {heading}\n\n" + "\n".join(lines) + "\n")
    parts.append(
        "## What is inside\n\n"
        f"- addioCable `{inside('ADDIOCABLE_VERSION')}`: the official version in the name, with our changes\n"
        f"- IONIQ Tools `{inside('IONIQ_TOOLS_VERSION')}`\n"
        "- Drivers for USB Wi-Fi sticks, under the GPL: `usb-wifi-source.tar.gz` is their source\n"
    )
    parts.append(
        "## Install\n\n"
        "Unzip the `USB-Install` zip onto an empty stick, and plug it into the parked car. "
        "This is an unofficial package: do not report problems with it to the original projects. "
        "Installing their own package replaces it.\n"
    )
    return "\n".join(parts)


def parsed(arguments: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(prog="release.py", description="Versions of the zip")
    does = parser.add_subparsers(dest="does", required=True)
    does.add_parser("title").add_argument("file")
    titles = does.add_parser("titles")
    titles.add_argument("base")
    titles.add_argument("head")
    does.add_parser("next")
    does.add_parser("notes")
    return parser.parse_args(arguments)


def main(arguments: list[str] | None = None) -> int:
    given = parsed(arguments)
    broken: list[str] = []
    try:
        if given.does == "title":
            broken = check_title(given.file)
        elif given.does == "titles":
            broken = check_titles(given.base, given.head)
        elif given.does == "next":
            if tag := next_release():
                print(tag)
        else:
            print(notes(), end="")
    except board.BoardError as error:
        print(f"❌ {error}", file=sys.stderr)
        return 2
    for one in broken:
        print(f"❌ {one}", file=sys.stderr)
    return 1 if broken else 0


if __name__ == "__main__":
    sys.exit(main())
