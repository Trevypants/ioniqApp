# Add-ons for the car

This is a public fork of `LocalPaperAI/ioniqApp`. Our own work is in `addons/`; the rest is the original project's. We add files and do not edit theirs, so that their updates merge without conflicts.

## The board

Work is tracked in GitHub issues on the [project board](https://github.com/users/Trevypants/projects/4), not in local notes.

- **Before starting,** read it (`python3 addons/tools/board.py show`), find or file the issue, and move it: `python3 addons/tools/board.py move <number> "In progress"`. Three cards at most are in progress.
- **When blocked,** move it to "Waiting" and say on whom or what: `move <number> Waiting --on "the owner, at the car"`.
- **One card is one result,** not one step. Its issue says when it is done. Comment on decisions, blockers and results only.
- **Every commit names its issue** in its last paragraph: `Refs: #<number>`.
- **A pull request closes the issues it finishes:** `Closes #<number>` in its description.
- **A design or plan names its issue** below its title: `Issue: #<number>`. Its status is only on the card. The pull request that finishes a plan's work removes the plan.

The checks need this once per clone:

```bash
pre-commit install --allow-missing-config
gh repo set-default Trevypants/ioniqApp
```

## Public and private

Issues, commits and logs of the checks are public. Nothing personal goes into them: no names, phone names, addresses, Wi-Fi passwords, car logs, jailbreak keys or Hyundai files.

## The original project

- `gh` in a fork may pick the original project. Give `-R Trevypants/ioniqApp` when you create an issue or a pull request.
- Do not write links or numbers of the original project's issues into ours: GitHub shows them there.
- A change offered to them starts on a new branch from `upstream/main`, without our files and without `Refs:`. Ask the owner before opening it.
- Release tags start with `aio-`: one that starts with `v` starts their release workflow.
