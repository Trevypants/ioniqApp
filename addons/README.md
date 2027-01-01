# Our add-ons

Everything in this folder is ours; the rest of the repository is the original project's. One zip holds addioCable, IONIQ Tools
and these add-ons. [bundle.env](bundle.env) says which versions.

| Folder | What it is |
| --- | --- |
| [updater](updater/docs/design.md) | The tile "Updates": fetches a new version over Wi-Fi after a drive, and installs it after a tap in the parked car |
| [comfort](comfort/docs/design.md) | Both front seats and the steering wheel on the card beside Android Auto |
| [maps-range](maps-range/docs/design.md) | The battery's range in Maps, counted with the car's own consumption. The change itself is in our fork of addioCable |
| [phone-switch](phone-switch/docs/design.md) | Switching between phones. Designed, not built |
| [pipelines](pipelines/docs/design.md) | How the zip gets its version, and how it is built and released |
| [tools](tools) | The checks and the scripts of the pipelines |

## Checks

`addons/tools/check.sh` runs every check of the add-ons in a container, the same ones as on GitHub. It needs Docker.
`pre-commit run --all-files` runs the ones of the tools.

## A signed release

The car takes only a zip that our release job signed. The signing key is a secret of the environment `release` on GitHub, which
only `main` may use; the car knows the public half, [release.pub](updater/keys/release.pub). There is no copy of the key. If it is
lost: make a new pair, commit the new public half, and install that version once from a USB stick.
