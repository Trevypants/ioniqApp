# Range in Maps from the car's own consumption: design

Issue: #13

Approved by the owner on 2026-12-31, after a second check by an independent reviewer.

"My call" = a choice made while writing, open to change.

## Intent

Maps promises more range than the car does. The owner wants Maps to count with the consumption the car itself expects,
and would rather arrive with more battery than predicted than with less. No test drive is needed first (decided by the
owner on 2026-12-31).

## The rule

1. The car's consumption = energy left in the battery / the range the car shows.
2. At every steady speed, Maps gets **the higher of** the car's consumption and what addioCable's formula gives today.

On a flat road Maps then does not promise more range than the car. At motorway speed it can promise less, because the
formula knows that fast driving costs more than the car's average. That also covers the first motorway kilometres after a
week in town: the car learns from past driving and needs some distance to adapt.

Calculated for Google Maps, a full battery at 5 °C and a car that shows 330 km:

| Steady speed | Maps today | Maps with this rule |
| --- | --- | --- |
| 50 km/h | 582 km | 326 km |
| 80 km/h | 438 km | 325 km |
| 100 km/h | 351 km | 325 km |
| 120 km/h | 282 km | 282 km |

An error in the battery size cancels out wherever the car's value is used, because Maps gets the same size.

## Goals

- Works in Google Maps (Android Auto) and in Apple Maps (CarPlay).
- Follows the car during a drive, within seconds of a change in its range.
- Without any usable range, now or from an earlier drive, exactly today's data goes out.

## Not in this design

- Learning from past drives, a new setting or a new screen.
- An exact match: hills, traffic and speed on the route stay Maps' own work. The car's average already contains some of
  that, so Maps can end up a little too cautious.

## Approaches

| | For | Against |
| --- | --- | --- |
| **A. The higher of the two, per speed (chosen, my call)** | Not above the car's range on the flat; needs no assumed speed | Cautious in slow traffic |
| B. Only the car's average, at every speed | Simplest | After a week in town, Maps would promise too much on the motorway |
| C. Raise the whole formula by one factor | Keeps its shape | Needs a guessed "normal" speed; after motorway driving it counts the speed twice |

## The car's value

- **Which range:** the car sends two, one from the drive computer and one from the instrument cluster. addioCable uses the
  first and ignores the second. We take the lower one, and log both.
- **Belonging together:** charge and range only count when both have come live from the car since the start, or since the
  car last slept, and when the result has been steady for 10 seconds. Otherwise the charge from before charging could
  meet the range from after it.
- **When not to calculate:** while charging and below 5 % battery. (My call.)
- **Limits:** below 100 Wh/km is ignored as an error. Above 400 Wh/km counts as 400: ignoring it would leave Maps with an
  older, more optimistic value.
- **Remembered:** the last good value is kept in a small file, also after the car is switched off. Without it, a start at
  8 % battery would show 47 km where the car shows 26. The file holds battery percent per km, which stays right when the
  battery size changes, and is only written when the value sent to Maps changes.
- **Steady routes:** the value moves in steps of 5 Wh/km, rounded up. It rises at once, and falls only when the car is a
  full step below that. This keeps Maps from planning again when the value sits on the edge of a step.

## What Maps gets

- **Google Maps:** addioCable already sends a table of losses per speed and power. The shortfall is added there, in every
  power column, also those for driving downhill. The table gets a row every 2.5 m/s instead of every 10, because Maps
  fills in between rows: the error goes from 8 % to under 1 %. The message stays well under its limit of 4,096 bytes.
- **Heating:** the shortfall is worked out with the lower of the measured heating power and the normal power for that
  temperature, and without the battery heater. Heating is highest at the start and then fades. Counting with the first
  minutes would hide the shortfall: 62 % promised on arrival after 150 km, where the car expects 54.5 %.
- **Apple Maps:** each of the ten fixed consumption values is raised to at least the car's value. The heating power sent
  next to them is then also the lower of the two, because the car's value already contains heating. Apple Maps still ends
  up somewhat more cautious than the table above.
- **The range number itself:** until the car's range arrives, addioCable sends one based on a fixed 180 Wh/km. It uses the
  remembered value instead.

## Not breaking the connection

`iap2bt` also makes the CarPlay and Android Auto connection, and any crash in it stops both.

- The rule is a separate Rust file of pure calculations. It cannot panic: no unwrap, no indexing, no division without a
  check. Without a result it returns nothing, and today's bytes go out unchanged.
- An unreadable or damaged file counts as no file.
- `libcpaac.so` and all other programs stay as they are.
- The way back is to install the official package again.

## Where the code lives

- The owner's public fork of addioCable (approved on 2026-12-31). `ev.rs` only gets the lines that call the new file, so
  that updates rarely conflict.
- It starts from the newest stable release, v1.2.104, not from a beta.
- Once it works in the car, it can be offered to the original project. The owner is asked first. If they take it, our
  change is dropped.

## The one zip

This repository builds the zip (#9) from source: addioCable from the owner's fork, and IONIQ Tools from its official release,
because nothing in it is changed. The official zip is not used.

- `addons/bundle.env` names both repositories, and of each one version and its exact commit. A new
  version is a change to that file, so it is reviewed and can be undone.
- A workflow here builds addioCable from that commit with its own scripts, places our add-ons with IONIQ Tools, and calls
  addioCable's `make-aio.sh`, which makes the zip and its checksums.
- The build stops if a version is not the commit it should be, if a test of the changed program fails, or if the finished
  zip does not contain exactly the `iap2bt` that was just built. Our fork of addioCable runs all its tests before a merge.
- The notes of a release name both versions and say that the package is unofficial.
- The first zip uses the stable pair, addioCable v1.2.104 and IONIQ Tools v2.8.66. (My call.)
- An official package installed later replaces our version. Neither project updates itself in the car.

## Tests

- Written before the code; the new file has 100 % coverage; addioCable's own tests keep passing.
- The message is decoded and the range calculated from it as Maps would, from 20 to 140 km/h and from -10 to 30 °C: never
  more than 1 % above the car's, on the flat and over hills, at the start and after 15 and 30 minutes of heating.
- Cases: no range, range 0, miles, charging, waking up after charging, 8 % at the start, a restart of the program, a
  damaged file, a changed battery size, the two ranges differing, a value on the edge of a step, extreme numbers.
- Apple Maps also at exactly 400 W of heating power, where addioCable sends a fixed text that would skip the change.

## Unknown until the first drive

- Whether Google Maps uses the table as the makers of addioCable worked out. Sign that it does: at the same percentage,
  the predicted arrival percentage is lower than before.
- Whether the two ranges of the car differ, and how fast the car adapts. The log shows both.
- The logs of the failed phone switch (#2) must be collected before this is installed.
