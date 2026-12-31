"""Brings updates as pull requests: official versions of addioCable into our fork, and new versions of the fork into the zip.

Usage: updates.py addiocable [version]    in a clone of our addioCable, on its branch `car`.
                                          Without a version: the newest stable one
       updates.py bundle                  in a clone of this repository, on `main`

Each version is offered once, and one at a time. Software of the original projects never merges by itself.
Exit 0 = fine, also when there is nothing to do, 2 = usage error, or GitHub or git did not answer.
"""

from __future__ import annotations

import argparse
import json
import re
import sys

import board
import release

OFFICIAL = "LocalPaperAI/addioCable-HyundaiCarplay"
FORK = "Trevypants/addioCable-HyundaiCarplay"
PIN = "third_party/ioniqapp.env"

VERSION_RE = re.compile(r"v\d+\.\d+\.\d+(?:-beta\d+)?")
CAR_TAG_RE = re.compile(r"([0-9a-f]{40})\trefs/tags/car-v(\d+)\.(\d+)\.(\d+)(?:-beta(\d+))?-(\d+)")
COMMIT_RE = re.compile(r"[0-9a-f]{40}")

READ_IT = (
    "This software has full rights in the car, so somebody reads the changes before it is merged. "
    "It never merges by itself."
)


def gh(*args: str, stdin: str | None = None) -> str:
    return board.run("gh", *args, stdin=stdin)


def git(*args: str, stdin: str | None = None) -> str:
    return board.run("git", *args, stdin=stdin)


def settings(text: str) -> dict[str, str]:
    return dict(line.split("=", 1) for line in text.splitlines() if "=" in line and not line.startswith("#"))


def offered_before(repository: str, branch: str) -> str | None:
    """Why this branch is not offered now, if it is not."""
    asked = gh("pr", "list", "-R", repository, "--state", "all", "--limit", "500", "--json", "number,headRefName,state")
    made = json.loads(asked)
    for one in made:
        if one["headRefName"] == branch:
            return f"{branch} was offered before, in pull request {one['number']}"
    for one in made:
        if one["headRefName"].startswith("update-") and one["state"] == "OPEN":
            return f"Pull request {one['number']} comes first"
    return None


def issue_titled(title: str, body: str) -> int:
    """The issue of that title, new if there is none, also when an earlier run stopped halfway."""
    asked = gh("issue", "list", "-R", board.REPOSITORY, "--state", "all", "--limit", "500", "--json", "number,title")
    for one in json.loads(asked):
        if one["title"] == title:
            return one["number"]
    made = gh("issue", "create", "-R", board.REPOSITORY, "--title", title, "--body-file", "-", stdin=body)
    return int(made.strip().rpartition("/")[2])


def open_pull_request(repository: str, base: str, branch: str, title: str, body: str) -> str:
    git("push", "-q", "origin", branch)
    args = ("-R", repository, "--base", base, "--head", branch, "--title", title, "--body-file", "-")
    return gh("pr", "create", *args, stdin=body).strip()


# --- addioCable


def is_inside(version: str) -> bool:
    return bool(git("tag", "--merged", "HEAD", "--list", version))


def update_addiocable(asked: str) -> str:
    version = asked or gh("release", "view", "-R", OFFICIAL, "--json", "tagName", "-q", ".tagName").strip()
    if not VERSION_RE.fullmatch(version):
        raise board.BoardError(f"{version!r} is no version of addioCable")
    git("fetch", "-q", f"https://github.com/{OFFICIAL}.git", "refs/tags/v*:refs/tags/v*")
    if is_inside(version):
        return f"Our addioCable holds {version} already"
    branch = f"update-{version}"
    if why := offered_before(FORK, branch):
        return why
    current = git("describe", "--tags", "--abbrev=0", "--match", "v*").strip()
    git("switch", "-q", "-c", branch)
    try:
        git("merge", "-q", "--no-ff", "-m", f"Merge {version} of the original project", version)
    except board.BoardError:
        files = git("diff", "--name-only", "--diff-filter=U").splitlines()
        git("merge", "--abort")
        number = issue_titled(
            f"addioCable {version} conflicts with our changes",
            f"The official {version} and our changes to addioCable touch the same lines:\n\n"
            + "".join(f"- `{one}`\n" for one in files)
            + f"\n**Done when** the branch `car` of our fork holds {version}.\n",
        )
        return f"{version} conflicts with our changes: issue {number}"
    made = open_pull_request(
        FORK,
        "car",
        branch,
        f"Update to the official {version}",
        f"The original project released {version}. This merges it with our changes.\n\n"
        f"What is new since {current}: https://github.com/{OFFICIAL}/compare/{current}...{version}\n\n"
        f"{READ_IT} After the merge it gets a version of ours, and the zip follows in a pull request of its own.\n",
    )
    return f"Opened {made}"


# --- the zip


def newest_of_ours(repository: str) -> tuple[str, str]:
    """Tag and commit of the newest version of our addioCable."""
    listed = git("ls-remote", "--tags", "--refs", f"https://github.com/{repository}.git", "car-v*")
    found = [one for line in listed.splitlines() if (one := CAR_TAG_RE.fullmatch(line))]
    if not found:
        raise board.BoardError(f"{repository}: no version of ours")
    # A beta comes before the version that it leads to.
    newest = max(found, key=lambda one: (*map(int, one.group(2, 3, 4)), int(one[5] or sys.maxsize), int(one[6])))
    return newest[0].rpartition("/")[2], newest[1]


def official_part(tag: str) -> str:
    return tag.removeprefix("car-").rpartition("-")[0]


def ioniq_tools_for(repository: str, commit: str) -> tuple[str, str]:
    """Version and commit of the IONIQ Tools that this addioCable is released with."""
    raw = "Accept: application/vnd.github.raw"
    pin = settings(gh("api", f"repos/{repository}/contents/{PIN}?ref={commit}", "-H", raw))
    version, ref = pin.get("IONIQAPP_VERSION", ""), pin.get("IONIQAPP_REF", "")
    if not VERSION_RE.fullmatch(version) or not COMMIT_RE.fullmatch(ref):
        raise board.BoardError(f"{PIN}: not the version and the commit of IONIQ Tools")
    return version, ref


def strongest_change(repository: str, old: str, new: str) -> str | None:
    """The title of the change that decides the next version of the zip, or none if nothing in it changed."""
    asked = gh("api", f"repos/{repository}/compare/{old}...{new}", "--jq", "[.commits[].commit.message]")
    titles = [release.TITLE_RE.fullmatch(message.partition("\n")[0]) for message in json.loads(asked)]
    changes = [one for one in titles if one and one[1] not in release.SILENT]
    if not changes:
        return None
    return max(changes, key=lambda one: (bool(one[2]), one[1] in release.NEW))[0]


def with_settings(text: str, new: dict[str, str]) -> str:
    for key, value in new.items():
        text = re.sub(rf"^{key}=.*$", f"{key}={value}", text, flags=re.MULTILINE)
    return text


def update_bundle() -> str:
    text = release.BUNDLE.read_text(encoding="utf-8")
    now = settings(text)
    repository, old = now["ADDIOCABLE_REPOSITORY"], now["ADDIOCABLE_VERSION"]
    tag, commit = newest_of_ours(repository)
    if tag == old:
        return f"The zip holds {tag} already"
    branch = f"update-{tag}"
    if why := offered_before(board.REPOSITORY, branch):
        return why
    tools, tools_commit = ioniq_tools_for(repository, commit)
    old_tools = now["IONIQ_TOOLS_VERSION"]
    only_ours = official_part(tag) == official_part(old) and tools == old_tools
    if only_ours:
        title = strongest_change(repository, old, tag)
        if title is None:
            return f"{tag} changes nothing in the zip"
        about = f"Our own change to addioCable, in {tag}. It merges by itself once the checks pass."
    else:
        title = f"feat: addioCable {official_part(tag)} and IONIQ Tools {tools}"
        about = (
            f"- addioCable: {old} becomes {tag}. Its changes were read when they came into our fork.\n"
            f"- IONIQ Tools: {old_tools} becomes {tools}, "
            f"https://github.com/{now['IONIQ_TOOLS_REPOSITORY']}/compare/{old_tools}...{tools}\n\n{READ_IT}"
        )
    number = issue_titled(f"Put {tag} into the zip", f"{about}\n\n**Done when** a release of the zip holds it.\n")
    git("switch", "-q", "-c", branch)
    new = {
        "ADDIOCABLE_VERSION": tag,
        "ADDIOCABLE_COMMIT": commit,
        "IONIQ_TOOLS_VERSION": tools,
        "IONIQ_TOOLS_COMMIT": tools_commit,
    }
    release.BUNDLE.write_text(with_settings(text, new), encoding="utf-8")
    message = f"{title}\n\nThe zip is built from {tag} and IONIQ Tools {tools}.\n\nRefs: #{number}\n"
    git("commit", "-q", "-F", "-", "--", str(release.BUNDLE), stdin=message)
    made = open_pull_request(board.REPOSITORY, "main", branch, title, f"{about}\n\nCloses #{number}\n")
    if only_ours:
        gh("pr", "merge", made, "--merge", "--auto")
    return f"Opened {made}"


def main(arguments: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="updates.py", description="Updates as pull requests")
    does = parser.add_subparsers(dest="does", required=True)
    does.add_parser("addiocable").add_argument("version", nargs="?", default="")
    does.add_parser("bundle")
    given = parser.parse_args(arguments)
    try:
        print(update_addiocable(given.version) if given.does == "addiocable" else update_bundle())
    except board.BoardError as error:
        print(f"❌ {error}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
