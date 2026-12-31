# Add-ons for the car

This is a public fork of `LocalPaperAI/ioniqApp`. Our own work is in `addons/`; the rest is the original project's. We add files and do not edit theirs, so that their updates merge without conflicts.

## The board

Work is tracked in GitHub issues on the [project board](https://github.com/users/Trevypants/projects/4), not in local notes.

- **Before starting,** read it (`python3 addons/tools/board.py show`), find or file the issue, and move it: `python3 addons/tools/board.py move <number> "In progress"`. Three cards at most are in progress.
- **When blocked,** move it to "Waiting" and say on whom or what: `move <number> Waiting --on "the owner, at the car"`.
- **One card is one result,** not one step. Its issue says when it is done. Comment on decisions, blockers and results only.
- **Every commit names its issue** in its last paragraph: `Refs: #<number>`.
- **Every commit's title says what kind of change it is,** such as `feat: a tile` or `fix(maps): the range`. The version of
  the zip follows from it: `feat`, `fix`, `perf` and `revert` make a new one, `docs`, `ci`, `test`, `chore` and `refactor` do not.
- **A pull request closes the issues it finishes:** `Closes #<number>` in its description.
- **A design or plan names its issue** below its title: `Issue: #<number>`. Its status is only on the card. The pull request that finishes a plan's work removes the plan.

The checks need this once per clone:

```bash
pre-commit install --allow-missing-config
gh repo set-default Trevypants/ioniqApp
```

## Public and private

Issues, commits and logs of the checks are public. Nothing personal goes into them: no names, phone names, addresses, Wi-Fi passwords, car logs, jailbreak keys or Hyundai files.

## Releases

- A merge into `main` builds the zip, and releases it as `aio-v…`, marked as not yet tried in the car. When it worked there,
  the owner runs the workflow "Accept".
- `addons/bundle.env` says what the zip is built from. Our changes to addioCable are in the owner's fork of it, on the branch
  `car`. Each merge there gets a tag, `car-v<official version>-<ours>`; a pull request here then moves `bundle.env` to it.
- The workflow "Updates" opens those pull requests, and the ones with a new official version. Read an official update before
  merging it, and tell the owner what changes in the car. A version is offered once: closing its pull request refuses it.
- Nothing is pushed to `main` or `car` directly.

## The original project

- `gh` in a fork may pick the original project. Give `-R Trevypants/ioniqApp` when you create an issue or a pull request.
- Do not write links or numbers of the original project's issues into ours: GitHub shows them there.
- A change offered to them starts on a new branch from `upstream/main`, without our files and without `Refs:`. Ask the owner before opening it.
- Never push a tag that starts with `v`, to either fork: it starts their release workflow.
