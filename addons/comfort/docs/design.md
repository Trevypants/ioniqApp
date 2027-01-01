# Seats and steering wheel beside Android Auto: design

Issue: #25

## What it is for

CarPlay can set the seats, Android Auto cannot. In split screen, IONIQ Tools shows a card with the car's power beside
Android Auto. Its bottom row gets controls for both front seats and the steering wheel, so that the map stays on screen.

## What the driver sees

| Part | Shows | A tap |
| --- | --- | --- |
| Driver, left | A bar: off in the middle, cooling to the left in blue, heating to the right in orange | On the left half one step to cooling, on the right half one step to heating |
| Steering wheel, middle | Orange when it is heated | On or off |
| Passenger, right | As for the driver | As for the driver |

- The row takes the place of two of the six data tiles. The other four can still be chosen.
- From heating to cooling the steps go through off: a seat never does both.
- A seat without ventilation has no left side, and one with two levels has two steps. The car says which it has.
- It shows what the car reports. After a tap it shows the wanted level for at most 3 seconds, then again what is real.
- Without our program, or before the car has said anything about its seats, the two data tiles are there as before.

## Ways to build it

1. **A small program of ours, and a small change to the card (chosen).** The original card loads our row, if it is there.
2. A card of our own instead of the original one. It would lose the power graph, or copy it and miss its updates.
3. Buttons on a page of their own in the card. Larger, but up to three taps away. The owner chose the row.

## How it works

- **The program** listens to the car's own messages about the seats (`0x496`, `0x475`) and the wheel (`0x418`). That
  connection cannot send.
- **Commands** go through addioCable's `iap2vs call-pair`, which refuses everything but its list of known climate commands,
  and lets go of a button that it pressed. If that call fails, letting go is sent once more. They are the ones that the car's own climate screen uses: `0x4A2` with
  the level for a seat, `0x4CA` for the wheel.
- **The name of the sender matters.** The car looks at the file name of the program that talks to it, and ignores one that is
  not on its list without saying so. So our program runs a copy of `iap2vs` with the name `TestCrypto`, as IONIQ Tools does.
- **The wheel's command is a switch-over,** not "on" or "off". It is sent once per tap, only when the car has said whether
  the wheel is on, and is not repeated.
- **Quick taps** count together: the last level is sent once.
- **The card and the program** exchange small files in `/tmp`, as the original card does. A web request from the card would
  crash the car's navigation.
- **Our change to the card** is a patch in this folder. The zip build applies it to the built files of IONIQ Tools, and
  stops if it does not fit exactly. Before the build it would change their version.

## Rules

- Nothing is sent without a tap. A tap older than 3 seconds is thrown away, also after a restart of the program.
- No command when the car has said nothing about that seat or the wheel, or not what it can do.
- If the car does not follow, that is shown. Nothing is tried again by itself.
- If the car has not said everything by 5, 30 and 120 seconds after the start, it is asked to, as its own screen does at the
  start. That changes nothing in the car.

## Tests

- First the test, then the code; 100% coverage of the program. The row is tested in the real card, by day and by night.
- The whole way on a computer: a tap in the card, the command that leaves, the car's answer, the card.
- The patch is applied to the version of IONIQ Tools that the zip is built from.
- The car's network is a virtual one there, with real messages. The emulator of the car's processor cannot pass those on, so
  the tests that listen run outside it.

## To find out in the car

- Whether the seats and the wheel follow. Some cars with a switch of their own for the wheel are known not to follow `0x4CA`.
- Whether the halves of a bar, about 16 mm wide, are easy to hit.
- Whether the card may read a file from our folder.
