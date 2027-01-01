#!/bin/bash
# Every check of our add-ons. Runs in the image of tools/Dockerfile:
#   addons/tools/check.sh           builds the image and runs the checks in it
#   addons/tools/check.sh inside <parts>    the checks themselves
# The parts do not depend on each other and run at the same time. Each writes its own log.
set -eu
cd "$(dirname "$0")/.."

if [ "${1:-}" != inside ]; then
    docker build -q -t ioniq-addons-check - < tools/Dockerfile > /dev/null
    inside() {
        docker run --rm --init --cap-add NET_ADMIN -v "$PWD/..:/repo" -v ioniq-addons-cargo:/usr/local/cargo/registry \
            -v ioniq-addons-target:/target ioniq-addons-check /repo/addons/tools/check.sh inside "$@"
    }
    parts="page whole_way shell_tests"
    for addon in updater comfort; do
        for part in style rust_tests car_binary car_processor licences; do
            parts="$parts $part:$addon"
        done
    done
    # In a container of its own: like whole_way it puts everything where it is in the car
    inside card &
    card=$!
    failed=0
    # shellcheck disable=SC2086 # one word for each part
    inside $parts || failed=1
    wait "$card" || failed=1
    [ "$failed" = 0 ] && echo "ALL PASS"
    exit "$failed"
fi

LOGS=$(mktemp -d)
trap 'rm -rf "$LOGS"' EXIT
export CARGO_TERM_COLOR=never

style() {
    cd "$1"
    cargo fmt --check
    CARGO_TARGET_DIR=/target/style cargo clippy --locked --all-targets
    # Names that start with an underscore hide something that is not used
    ! grep -rnE 'let _\b|\bas _\b|\b_[a-z][a-z0-9_]*\s*[:,|=)]' src tests --include='*.rs'
}

rust_tests() {
    cd "$1"
    CARGO_TARGET_DIR="/target/tests-$1" cargo llvm-cov --locked --all-targets --show-missing-lines \
        --fail-under-lines 100 --fail-under-functions 100 --fail-under-regions 100
}

car_binary() {
    cd "$1"
    CARGO_TARGET_DIR=/target/car \
        cargo build --locked --release --target x86_64-unknown-linux-musl
    program=/target/car/x86_64-unknown-linux-musl/release/$1
    readelf -h "$program" | grep -q 'Type: *EXEC'
    python3 ../tools/check_cpu.py "$program"
}

# The tests once more, built as for the car, on a processor that can do no more than the car's: the newest one in this
# emulator without AVX, and two things that every Atom has on top
car_processor() {
    cd "$1"
    # This emulator does not know the car's network. What listens to it is tested without the emulator, in rust_tests
    without=""
    if [ "$1" = comfort ]; then
        without="--skip cli::tests::serves --skip ear::tests::hears --skip program::tests::a_sender --skip program::tests::a_tap"
    fi
    # shellcheck disable=SC2086 # several words
    CARGO_TARGET_DIR=/target/car-tests \
        CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_RUNNER="qemu-x86_64 -cpu Westmere,+movbe,+rdrand" \
        cargo test --locked --target x86_64-unknown-linux-musl -- $without
}

licences() {
    cd "$1"
    cargo deny --locked check
}

page() {
    python3 ../scripts/check_qml.py
    # The same rules as for the original pages: the car's Qt reads no newer JavaScript
    qmllint updater/package/Updates.qml updater/tests/tst_page.qml comfort/package/Comfort.qml comfort/tests/tst_card.qml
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

card() {
    cd comfort
    CARGO_TARGET_DIR=/target/card cargo build --locked
    python3 -B tests/car.py /target/card/debug/comfort > "$LOGS/card.out" 2>&1 || { cat "$LOGS/card.out"; return 1; }
    grep -E '^Totals: [1-9][0-9]* passed, 0 failed, 0 skipped' "$LOGS/card.out"
    if grep -E '(Comfort|Card).qml:[0-9]' "$LOGS/card.out"; then return 1; fi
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

shift
parts=$*
[ -n "$parts" ] || { echo "which parts?" >&2; exit 2; }
for part in $parts; do
    (set -eu; "${part%:*}" "${part#*:}") > "$LOGS/$part.log" 2>&1 &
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
