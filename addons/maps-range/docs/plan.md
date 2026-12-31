# Range in Maps from the car's own consumption: build plan

Issue: #13

Design: `addons/maps-range/docs/design.md`. Code: the owner's fork of addioCable, branch `range-from-car`, started from
v1.2.104. Each step starts with a failing test.

1. **The rule**, new file `car_consumption.rs`. `Reading` (charge, two ranges, battery size, charging) gives battery
   percent per km or nothing. `CarConsumption` keeps the last good one, waits 10 seconds when it jumps by more than 10 %,
   and gives steps of 5 Wh/km. `Formula::shortfall_w` gives the missing power at a speed. `raise_values` lifts Apple's
   values. Reading and writing the file. 100 % coverage.
2. **Live values** in `ev.rs`: charge and both ranges are only set by live frames, and forgotten when the bus goes quiet.
3. **Google Maps** in `encode_aa_energy_model_live`: rows every 2.5 m/s with the shortfall. Without a value, today's
   bytes. The test works out the range from the finished message, like Maps does.
4. **Apple Maps** in `EvModels`: raised values and the lower heating power, also at 400 W.
5. **The loop and the start**, `follow_live` and `main.rs`: load, follow, save, log.
6. **Check:** all tests, coverage of the new file, clippy on the new file, a build for the car on GitHub.
