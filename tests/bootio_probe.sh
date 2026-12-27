#!/usr/bin/env bash
# tests/bootio_probe.sh - harness for tests/bootio_probe.s (issue #49): the IORequest a bootblock receives in A1 and
# the caller's stack trackdisk uses. DF0: a scratch OFS disk whose bootblock is the probe; its startup-sequence then
# waits, so that "M6Y" also shows the strap going on to dos after the bootblock returned.
# Usage: tests/bootio_probe.sh <rom> <session name> [timeout s, default 60] [-- amiberry-session start options]
set -u
ROM="${1:?rom}"; NAME="${2:?session name}"; TMO="${3:-60}"
shift $(( $# < 3 ? $# : 3 )); [ "${1:-}" = "--" ] && shift
A=.claude/skills/amiberry/scripts/amiberry-session
OUT=build/bootio/$NAME; mkdir -p "$OUT"
vasmm68k_mot -Fbin -m68000 -quiet -o "$OUT/bb.bin" tests/bootio_probe.s || { echo "vasm failed"; exit 2; }
ID=$(date +%s%N)
xdftool "$OUT/fmt_$ID.adf" format Probe >/dev/null || { echo "xdftool failed"; exit 2; }
python3 -I tests/patch_bootblock.py "$OUT/fmt_$ID.adf" "$OUT/bb.bin" "$OUT/bio_$ID.adf" >"$OUT/patch.log" \
  || { cat "$OUT/patch.log"; exit 2; }
"$A" start --name "$NAME" --rom "$ROM" --adf "$OUT/bio_$ID.adf" "$@" >/dev/null || { echo "start failed"; exit 2; }
LOG=build/amiberry/sessions/$NAME/serial.log
rc=0
"$A" wait-serial "$NAME" "BIO END" "$TMO" >/dev/null || { echo "no BIO END"; rc=1; }
"$A" wait-serial "$NAME" "M6Y STRAP BOOTED OK" 30 >/dev/null || { echo "no M6Y after the bootblock"; rc=1; }
"$A" stop "$NAME" >/dev/null
tr -d '\r' < "$LOG" | grep -a -E '^BIO |^M6Y'
[ "$(tr -d '\r' < "$LOG" | grep -a -c -E '^BIO (UNIT|PORT|CHIP|STACK|CONTENDED) OK')" -eq 5 ] || rc=1
[ $rc -eq 0 ] && echo "BOOTIO PASS" || echo "BOOTIO FAIL"
exit $rc
