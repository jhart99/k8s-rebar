#!/bin/sh
# Stub-based test harness for entrypoint.sh (auto Arc GPU identification).
# POSIX sh, no root, no network. Technique: PATH shims (tests/fixtures/lspci,
# tests/fixtures/setpci) stand in for pciutils, a fake sysfs tree is fed via
# HOST_SYS_PATH. Most runs use DRY_RUN=true + SLEEP_AFTER=false so assertions
# are made on stdout and the exit code only; the failure-path cases (11-12)
# run for real against the shims and are guaranteed to abort before any write.
#
# Usage: sh tests/run-tests.sh
# Exits nonzero if any case fails.
set -u

TESTS_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_DIR=$(dirname "$TESTS_DIR")
ENTRYPOINT="$REPO_DIR/entrypoint.sh"
FIXTURES="$TESTS_DIR/fixtures"

TOTAL=0
PASSED=0
FAILED=0
CUR=""
CUR_SUB=""
LAST_ERR=""
RC=0
OUT=""
SNAP_OUT=""

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT INT TERM

set_err() {
  if [ -z "$LAST_ERR" ]; then
    if [ -n "$CUR_SUB" ]; then
      LAST_ERR="[$CUR_SUB] $1"
    else
      LAST_ERR="$1"
    fi
    SNAP_OUT="$OUT" # keep the output of the failing run for diagnostics
  fi
}

expect_rc() {
  if [ "$RC" -eq "$1" ]; then return 0; fi
  set_err "expected exit code $1, got $RC"
  return 1
}

expect_out() {
  if printf '%s\n' "$OUT" | grep -qF -- "$1"; then return 0; fi
  set_err "output missing: $1"
  return 1
}

expect_not_out() {
  if printf '%s\n' "$OUT" | grep -qF -- "$1"; then
    set_err "output unexpectedly contains: $1"
    return 1
  fi
  return 0
}

begin_case() {
  CUR="$1"
  CUR_SUB=""
  LAST_ERR=""
}

end_case() {
  if [ -z "$LAST_ERR" ]; then
    TOTAL=$((TOTAL + 1))
    PASSED=$((PASSED + 1))
    echo "PASS: $CUR"
  else
    TOTAL=$((TOTAL + 1))
    FAILED=$((FAILED + 1))
    echo "FAIL: $CUR"
    echo "      $LAST_ERR"
    echo "      captured output:"
    printf '%s\n' "$SNAP_OUT" | while IFS= read -r line; do echo "      | $line"; done
  fi
}

# mk_sysfs <tag> <vram-bytes-or-empty> -> prints fake sysfs root path.
# Layout mirrors real sysfs: bus/pci/devices/<bdf> is a symlink into
# devices/pci0000:00/<root-port>/<bdf> so the parent walk terminates at a
# pci0000:00 node.
mk_sysfs() {
  root="$TMP/sys-$1"
  mkdir -p "$root/devices/pci0000:00/0000:00:01.0/0000:03:00.0"
  mkdir -p "$root/bus/pci/devices"
  ln -sfn "$root/devices/pci0000:00/0000:00:01.0/0000:03:00.0" \
          "$root/bus/pci/devices/0000:03:00.0"
  # A bound driver, so the 'Unbinding' log line (and the unbind write) would
  # really happen if a run ever got past the dry-run/abort gates: test 11
  # asserts it does not.
  mkdir -p "$root/bus/pci/drivers/xe"
  : > "$root/bus/pci/drivers/xe/unbind"
  ln -sfn "$root/bus/pci/drivers/xe" \
          "$root/devices/pci0000:00/0000:00:01.0/0000:03:00.0/driver"
  if [ -n "$2" ]; then
    printf '%s\n' "$2" > "$root/devices/pci0000:00/0000:00:01.0/0000:03:00.0/mem_info_vram_total"
  fi
  printf '%s\n' "$root"
}

# run_ep <tag> <GPU_MEMORY_SIZE> <device-id> <sysfs-root> [target-bdf] [marker-file]
# Runs entrypoint.sh in dry-run mode against the fixtures; sets RC and OUT.
run_ep() {
  _tag=$1
  _size=$2
  _devid=$3
  _root=$4
  _bdf=${5:-}
  _marker=${6:-}
  PATH="$FIXTURES:$PATH" \
  HOST_SYS_PATH="$_root" \
  FIXTURE_DEVICE_ID="$_devid" \
  GPU_MEMORY_SIZE="$_size" \
  TARGET_PCI_BDF="$_bdf" \
  DRY_RUN=true \
  SLEEP_AFTER=false \
  MARKER_FILE="$_marker" \
  sh "$ENTRYPOINT" > "$TMP/out" 2>&1
  RC=$?
  OUT=$(cat "$TMP/out")
}

SYS_NOVRAM=$(mk_sysfs novram "")
SYS_12G=$(mk_sysfs g12 12884901888)
SYS_6G=$(mk_sysfs g6 6442450944)
SYS_BIG=$(mk_sysfs big 38654705664)
# 26 digits: all-numeric but far past the 12-digit sanity bound — must be
# rejected as unparseable/out-of-range before any numeric test runs.
SYS_HUGE=$(mk_sysfs huge "12345678901234567890123456")

echo "=== k8s-rebar entrypoint test harness ==="

# 1. Known ID 8086:e20b (B580), no sysfs VRAM -> exp 14, source=known-id
begin_case "1-known-id-b580-no-sysfs-vram"
run_ep c1 auto 8086:e20b "$SYS_NOVRAM"
expect_rc 0
expect_out "Identified GPU 8086:e20b as Intel Arc B580 (12288 MiB VRAM)"
expect_out "Target BAR size: 16G (Exponent: 14, source=known-id)"
expect_out "Found GPU: 0000:03:00.0 behind Root Port: 0000:00:01.0"
expect_out "[DRY-RUN]"
end_case

# 2. Known ID 8086:e20b with sysfs VRAM 12 GiB -> exp 14, source=sysfs-vram
begin_case "2-known-id-b580-sysfs-vram"
run_ep c2 AUTO 8086:e20b "$SYS_12G"
expect_rc 0
expect_out "Identified GPU 8086:e20b as Intel Arc B580 (12288 MiB VRAM)"
expect_out "Target BAR size: 16G (Exponent: 14, source=sysfs-vram)"
end_case

# 3. Unknown ID with sysfs VRAM 6 GiB -> exp 13, source=sysfs-vram
begin_case "3-unknown-id-sysfs-vram"
run_ep c3 Auto 8086:56a7 "$SYS_6G"
expect_rc 0
expect_out "Target BAR size: 8G (Exponent: 13, source=sysfs-vram)"
end_case

# 4. Unknown ID, no VRAM info -> exp 14, source=fallback, warning emitted
begin_case "4-unknown-id-fallback-16g"
run_ep c4 "" 8086:56a7 "$SYS_NOVRAM"
expect_rc 0
expect_out "WARNING"
expect_out "Target BAR size: 16G (Exponent: 14, source=fallback)"
end_case

# 5. Override GPU_MEMORY_SIZE=8GB -> exp 13 regardless of fixtures
#    (fixture is an unknown ID with 6 GiB sysfs VRAM, which must be ignored)
begin_case "5-override-8gb-wins-over-fixtures"
run_ep c5 8GB 8086:56a7 "$SYS_6G"
expect_rc 0
expect_out "Target BAR size: 8G (Exponent: 13, source=override)"
end_case

# 6. Known ID A310 (8086:56a6, 4 GiB) -> exp 12, source=known-id
begin_case "6-known-id-a310-4gib"
run_ep c6 auto 8086:56a6 "$SYS_NOVRAM"
expect_rc 0
expect_out "Identified GPU 8086:56a6 as Intel Arc A310 (4096 MiB VRAM)"
expect_out "Target BAR size: 4G (Exponent: 12, source=known-id)"
end_case

# 7. Sysfs VRAM > 32 GiB -> exit 1 with [ERROR]
begin_case "7-sysfs-vram-over-32gib-errors"
run_ep c7 auto 8086:e20b "$SYS_BIG"
expect_rc 1
expect_out "[ERROR]"
end_case

# 8. Malformed TARGET_PCI_BDF -> exit 1 (validation)
begin_case "8-invalid-target-bdf-rejected"
run_ep c8 auto 8086:e20b "$SYS_NOVRAM" "../../../etc"
expect_rc 1
expect_out "[ERROR]"
end_case

# 9. Regression: every legacy value 2GB..32GB maps to exponents 11..15
#    exactly as before (source=override in all cases).
begin_case "9-legacy-size-mapping-regression"
for pair in 2G:11 2GB:11 4G:12 4GB:12 8G:13 8GB:13 16G:14 16GB:14 32G:15 32GB:15; do
  CUR_SUB=${pair%:*}
  run_ep "c9-$CUR_SUB" "$CUR_SUB" 8086:e20b "$SYS_NOVRAM"
  expect_rc 0
  expect_out "Target BAR size: ${CUR_SUB%B} (Exponent: ${pair#*:}, source=override)"
done
CUR_SUB=""
end_case

# 10. sh -n entrypoint.sh tests/run-tests.sh is clean
begin_case "10-sh-n-syntax-check"
if sh -n "$ENTRYPOINT" 2> "$TMP/syn-ep" && sh -n "$0" 2> "$TMP/syn-tests"; then
  :
else
  set_err "sh -n failed: $(cat "$TMP/syn-ep" "$TMP/syn-tests")"
fi
end_case

# 11. setpci returns garbage for the pre-flight ECAP read -> exit 1 with
#     [ERROR], and NO write sequence ran (no unbind, no root-port removal,
#     no register write in the shim log).
begin_case "11-ecap-read-garbage-aborts-before-any-write"
rm -f "$TMP/setpci-log"
PATH="$FIXTURES:$PATH" \
HOST_SYS_PATH="$SYS_NOVRAM" \
FIXTURE_DEVICE_ID="8086:e20b" \
FIXTURE_ECAP_READ="zz" \
SETPCI_LOG="$TMP/setpci-log" \
GPU_MEMORY_SIZE="auto" \
TARGET_PCI_BDF="" \
DRY_RUN=false \
SLEEP_AFTER=false \
MARKER_FILE="" \
sh "$ENTRYPOINT" > "$TMP/out" 2>&1
RC=$?
OUT=$(cat "$TMP/out")
expect_rc 1
expect_out "[ERROR] Unexpected ECAP_REBAR read: zz"
expect_not_out "Unbinding"
expect_not_out "Removing Root Port"
expect_not_out "Programming ECAP_REBAR"
if [ -f "$TMP/setpci-log" ]; then
  if grep -q 'ECAP_REBAR+0x08.l=' "$TMP/setpci-log"; then
    set_err "setpci log contains a register write: $(cat "$TMP/setpci-log")"
  fi
  if grep -q 'COMMAND=' "$TMP/setpci-log"; then
    set_err "setpci log contains a COMMAND write: $(cat "$TMP/setpci-log")"
  fi
fi
end_case

# 12. lspci failing (nonzero) is a tool error -> exit 1 with [ERROR], never
#     the exit-0 'no GPU' path (which would mean the marker gets written).
begin_case "12-lspci-failure-is-an-error-not-no-gpu"
PATH="$FIXTURES:$PATH" \
HOST_SYS_PATH="$SYS_NOVRAM" \
FIXTURE_LSPCI_FAIL=1 \
GPU_MEMORY_SIZE="auto" \
TARGET_PCI_BDF="" \
DRY_RUN=true \
SLEEP_AFTER=false \
MARKER_FILE="" \
sh "$ENTRYPOINT" > "$TMP/out" 2>&1
RC=$?
OUT=$(cat "$TMP/out")
expect_rc 1
expect_out "[ERROR] lspci failed"
expect_not_out "No discrete Intel Arc GPU found"
end_case

# 13. DRY_RUN=true must never write MARKER_FILE (a dry run signals nothing).
begin_case "13-dry-run-writes-no-marker"
MARKER13="$TMP/marker-13"
rm -f "$MARKER13"
run_ep c13 auto 8086:e20b "$SYS_NOVRAM" "" "$MARKER13"
expect_rc 0
expect_out "[DRY-RUN]"
if [ -e "$MARKER13" ]; then
  set_err "marker file exists after a dry run"
fi
end_case

# 14. 26-digit sysfs VRAM is rejected before any numeric test -> fallback
#     path plus the unparseable/out-of-range warning (not 'non-positive',
#     and not an arithmetic abort).
begin_case "14-vram-26-digit-unparseable-falls-back"
run_ep c14 auto 8086:56a7 "$SYS_HUGE"
expect_rc 0
expect_out "Ignoring unparseable/out-of-range VRAM value"
expect_out "Target BAR size: 16G (Exponent: 14, source=fallback)"
end_case

echo "--- results: total=$TOTAL passed=$PASSED failed=$FAILED ---"
if [ "$FAILED" -gt 0 ]; then
  exit 1
fi
exit 0
