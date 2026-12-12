#!/usr/bin/env bash
# tests/loadwb12_probe.sh - harness for tests/loadwb12_probe.s: the Workbench started as LoadWb 1.2 does (no startup
# message, entry tag+28, or tag+36 with "d") must open its desktop. DF0: scratch OFS disk whose startup-sequence runs
# the probe; the desktop is captured (desktop.png in the session directory).
# Usage: tests/loadwb12_probe.sh <rom> <session name> [n|d] [timeout s, default 180]
set -u
ROM="${1:?rom}"; NAME="${2:?session name}"; CASE="${3:-n}"; TMO="${4:-180}"
A=.claude/skills/amiberry/scripts/amiberry-session
OUT=build/loadwb12/$NAME; mkdir -p "$OUT"
vasmm68k_mot -Fhunkexe -kick1hunks -quiet -o "$OUT/loadwb12_probe" tests/loadwb12_probe.s || { echo "vasm failed"; exit 2; }
ADF="$OUT/lwb12_$(date +%s%N).adf"
printf 'df0:loadwb12_probe %s\n' "$CASE" > "$OUT/startup"
xdftool "$ADF" create + format Probe ofs + boot install + makedir s + write "$OUT/startup" s/startup-sequence \
  + write "$OUT/loadwb12_probe" loadwb12_probe >/dev/null || { echo "xdftool failed"; exit 2; }
"$A" start --name "$NAME" --rom "$ROM" --adf "$ADF" >/dev/null || { echo "start failed"; exit 2; }
SES=build/amiberry/sessions/$NAME
"$A" wait-serial "$NAME" "LWB12 END" "$TMO"; rc=$?
"$A" shot "$NAME" desktop.png --via ipc >/dev/null
grep -a 'LWB12' "$SES/serial.log"
"$A" stop "$NAME" >/dev/null
[ $rc -eq 0 ] || { echo "no LWB12 END"; exit 1; }
grep -aq 'LWB12 DESKTOP OK' "$SES/serial.log"
