#!/bin/bash
# Every check of our add-ons. Runs in the image of tools/Dockerfile:
#   addons/tools/check.sh           builds the image and runs the checks in it
#   addons/tools/check.sh inside    the checks themselves
# The parts do not depend on each other and run at the same time. Each writes its own log.
set -eu
cd "$(dirname "$0")/.."

if [ "${1:-}" != inside ]; then
    docker build -q -t ioniq-addons-check - < tools/Dockerfile > /dev/null
    exec docker run --rm --init -v "$PWD/..:/repo" -v ioniq-addons-cargo:/usr/local/cargo/registry \
        -v ioniq-addons-target:/target ioniq-addons-check /repo/addons/tools/check.sh inside
fi

LOGS=$(mktemp -d)
trap 'rm -rf "$LOGS"' EXIT
export CARGO_TERM_COLOR=never

style() {
    cd updater
    cargo fmt --check
    CARGO_TARGET_DIR=/target/style cargo clippy --locked --all-targets
    # Names that start with an underscore hide something that is not used
    ! grep -rnE 'let _\b|\bas _\b|\b_[a-z][a-z0-9_]*\s*[:,|=)]' src tests --include='*.rs'
}

rust_tests() {
    cd updater
    CARGO_TARGET_DIR=/target/tests cargo llvm-cov --locked --all-targets --show-missing-lines \
        --fail-under-lines 100 --fail-under-functions 100 --fail-under-regions 100
}

car_binary() {
    cd updater
    CARGO_TARGET_DIR=/target/car \
        cargo build --locked --release --target x86_64-unknown-linux-musl
    program=/target/car/x86_64-unknown-linux-musl/release/updater
    readelf -h "$program" | grep -q 'Type: *EXEC'
    python3 ../tools/check_cpu.py "$program"
}

# The tests once more, built as for the car, on a processor that can do no more than the car's: the newest one in this
# emulator without AVX, and two things that every Atom has on top
car_processor() {
    cd updater
    CARGO_TARGET_DIR=/target/car-tests \
        CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_RUNNER="qemu-x86_64 -cpu Westmere,+movbe,+rdrand" \
        cargo test --locked --target x86_64-unknown-linux-musl
}

licences() {
    cd updater
    cargo deny --locked check
}

page() {
    python3 ../scripts/check_qml.py
    # The same rules as for the original pages: the car's Qt reads no newer JavaScript
    qmllint updater/package/Updates.qml updater/tests/tst_page.qml
    port=8799
    python3 updater/tests/stand_in.py "$port" &
    stand_in=$!
    trap 'kill "$stand_in"' EXIT
    # A warning is a mistake in the page that Qt does not stop for
    qmltestrunner -input updater/tests/tst_page.qml > "$LOGS/page.out" 2>&1 || { cat "$LOGS/page.out"; return 1; }
    # Without graphics it ends well and has tested nothing
    grep -E '^Totals: [1-9][0-9]* passed, 0 failed, 0 skipped' "$LOGS/page.out"
    if grep 'Updates.qml:[0-9]' "$LOGS/page.out"; then return 1; fi
}

whole_way() {
    python3 -B updater/tests/whole_way.py /target/whole-way
}

shell_tests() {
    git -c safe.directory=/repo ls-files -co --exclude-standard '*.sh' | xargs shellcheck -S warning
    find . -path '*/tests/*.sh' -not -path '*/target/*' | sort > "$LOGS/shell-tests"
    mkdir "$LOGS/kcov"
    while IFS= read -r test; do
        # Once in the car's own kind of shell, and once in the one that can be measured
        TEST_SHELL="busybox sh" bash "$test"
        TEST_SHELL=bash kcov --include-path="$PWD" --exclude-pattern=/tests/,/target/,tools/check.sh \
            "$LOGS/kcov/$(echo "$test" | tr ./ __)" "$test"
    done < "$LOGS/shell-tests"
    [ ! -s "$LOGS/shell-tests" ] || kcov --merge "$LOGS/kcov/all" "$LOGS"/kcov/*
    python3 tools/shell_coverage.py "$LOGS/kcov/all" "$PWD"
}

parts="style rust_tests car_binary car_processor licences page whole_way shell_tests"
for part in $parts; do
    (set -eu; "$part") > "$LOGS/$part.log" 2>&1 &
    echo "$!" > "$LOGS/$part.pid"
done
failed=""
for part in $parts; do
    if wait "$(cat "$LOGS/$part.pid")"; then
        echo "ok: $part"
    else
        failed="$failed $part"
        echo "== FAILED: $part"
        tail -60 "$LOGS/$part.log"
    fi
done
[ -z "$failed" ] || { echo "FAILED:$failed"; exit 1; }
echo "ALL PASS"
