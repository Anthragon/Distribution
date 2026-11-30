#!/usr/bin/env bash
#
# Smoke test: boots the OS image in qemu (headless) and checks that the kernel
# reaches its idle state without a kernel panic.
#
# usage: smoke.sh <timeout_seconds> <serial0_file> <serial1_file> <qemu command...>
#
# The qemu command must already redirect its first serial port to <serial0_file>
# and the second one to <serial1_file> (zig build smoke does that for you).
#
# Environment overrides:
#   SMOKE_SUCCESS   text that means "the kernel is up"      (default: Entering in sleep mode)
#   SMOKE_FAIL      grep -E pattern that means "it crashed" (default: KERNEL PANIC|Stack trace:)
#
# Exit code: 0 = booted and reached idle, 1 = panic / qemu died / timeout.

if [ "$#" -lt 4 ]; then
    echo "usage: $0 <timeout_seconds> <serial0_file> <serial1_file> <qemu command...>" >&2
    exit 2
fi

timeout_s=$1; ser0=$2; ser1=$3; shift 3
success=${SMOKE_SUCCESS:-Entering in sleep mode}
fail_re=${SMOKE_FAIL:-KERNEL PANIC|Stack trace:}

outdir=$(dirname "$ser0")
mkdir -p "$outdir"
rm -f "$ser0" "$ser1" "$outdir/qemu.out"
: > "$ser0"; : > "$ser1"

"$@" > "$outdir/qemu.out" 2>&1 &
qemu_pid=$!

cleanup() { kill "$qemu_pid" 2>/dev/null; wait "$qemu_pid" 2>/dev/null; }
trap cleanup EXIT

show_logs() {
    echo "---- last serial0 (kernel stdout) ----";  tail -n 25 "$ser0"
    echo "---- last serial1 (kernel stderr) ----";  tail -n 25 "$ser1"
    if [ -s "$outdir/qemu.out" ]; then
        echo "---- qemu output ----"; tail -n 15 "$outdir/qemu.out"
    fi
}
fail() {
    echo "smoke: FAIL - $1" >&2
    show_logs >&2
    exit 1
}

deadline=$((SECONDS + timeout_s))
start=$SECONDS
while [ "$SECONDS" -lt "$deadline" ]; do
    if grep -qE "$fail_re" "$ser0" "$ser1" 2>/dev/null; then
        fail "kernel panic detected"
    fi
    if grep -qF "$success" "$ser0" 2>/dev/null; then
        # one last look: a panic printed right after the marker still counts
        sleep 1
        if grep -qE "$fail_re" "$ser0" "$ser1" 2>/dev/null; then
            fail "kernel panic detected"
        fi
        echo "smoke: OK - kernel reached idle in $((SECONDS - start))s"
        exit 0
    fi
    if ! kill -0 "$qemu_pid" 2>/dev/null; then
        fail "qemu exited before the kernel reached idle"
    fi
    sleep 0.5
done

if [ ! -s "$ser0" ]; then
    fail "timeout after ${timeout_s}s with no serial output (the bootloader probably failed before the kernel started)"
fi
fail "timeout after ${timeout_s}s without reaching idle (expected: '$success')"
