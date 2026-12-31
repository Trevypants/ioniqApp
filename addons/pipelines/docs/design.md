# Pipelines: design

Issue: #17

Approved by the owner on 2026-12-31. Added at the owner's request: both forks have versions.

"My call" = a choice made while writing, open to change.

## Intent

The owner wants as much as possible to run by itself, like in the trader project: checks on a pull request, and a new
version with everything built when it is merged.

## What happens

| When | What runs by itself |
| --- | --- |
| A pull request is opened | All tests of the changed project, the board's rules, our own checks, and the whole zip is built, to try before merging |
| It is merged to `main` | A version number, a tag, the zip with checksums, and a release marked "not yet tried in the car" |
| It worked in the car | One button, "Accept", makes that release the current one |
| addioCable has a new stable version | Once a week: a pull request with that update in our fork of it, checked like any other |
| Our addioCable fork has a new version | Once a day: a pull request here that moves the zip to it, and to the IONIQ Tools it was released with |

Deploying to the car is the updater (#16). It only offers accepted releases. Until it exists, the zip goes on a stick.

## Taken from the trader project

- The version follows from the commits: `feat` raises the middle number, `fix` the last, `!` the first. Commits that only
  change documents make no release. A check refuses commits without such a word, except those of the original projects.
- One release at a time, with the changes as its notes.
- The checks are defined once, in `.pre-commit-config.yaml`, and GitHub runs the same ones.
- Actions are pinned to one exact version, and each job gets only the rights it needs.
- Trying first, accepting later, like its development and production.

## Different from it

- **No commit back to `main`.** The trader writes the version into a file, which needs a robot that may pass the branch
  rules. Here the newest tag is the version. (My call.)
- **Tags start with `aio-v`,** because one that starts with `v` starts the original project's release.
- **No budget to watch:** GitHub's own runners are free for public repositories.
- **Weekly, not at each update:** the original projects had up to 22 stable releases in a day. (My call.)
- **One update at a time, and each version once.** A closed pull request is a no to that version. (My call.)
- **IONIQ Tools follows addioCable,** which names the version it was tested with. So the two always fit. (My call.)
- **Updates from them are never merged by themselves.** The software runs with full rights in the car, so somebody reads
  them first. A conflict becomes a card on the board. (My call.)

## The two forks

- **IONIQ Tools fork (this one):** `main` is ours. It holds the add-ons, `addons/bundle.env` and all pipelines.
- **addioCable fork:** `main` stays the same as the original. A new branch `car`, the default one, is the newest stable
  release plus our changes. Its own checks run as they are, so its workflow files stay unchanged and do not conflict.
  One small workflow of ours tags each merge as `car-v<official version>-<our revision>`, such as `car-v1.2.104-1`. The
  zip is built from such a tag, and the car shows it as addioCable's version.

## Rules on `main` and `car`

- Changes only by pull request, with green checks. No force push, no deleting.
- Merged with a merge commit, never squashed: otherwise the next update of an original project would conflict.
- Our own pull requests merge by themselves once the checks are green. Those with an update do not.

## Safety

- Checks of a pull request get no secrets and cannot publish.
- The zip is only published by the job that built and tested it.
- A release is never changed afterwards. A mistake gets a new version.

## What the owner has to do once

1. Switch on the pipelines of the addioCable fork: one button on its Actions page.
2. Create a small GitHub App for the update pull requests, from a link that fills in the form. GitHub's standard key
   cannot change workflow files, and its pull requests start no checks. Everything else works without the app, so it can
   come last.

## Order

1. Checks, versions, the zip and releases. The first release holds the range fix.
2. The rules on both branches, and merging by itself.
3. The weekly updates, with the app.
