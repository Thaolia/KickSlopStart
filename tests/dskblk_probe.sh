#!/usr/bin/env bash
# tests/dskblk_probe.sh - harness for tests/dskblk_probe.s: a program holding the disk controller through
# disk.resource GetUnit gets its own DSKBLK in dru_DiscBlock, with a0 = $DFF000. DF0: scratch OFS disk whose
# startup-sequence runs the probe (the probe reads a track of that disk). Passes on "DSKB HANDLER OK 00DFF000".
# Usage: tests/dskblk_probe.sh <rom> <session name> [timeout s, default 180]
set -u
ROM="${1:?rom}"; NAME="${2:?session name}"; TMO="${3:-180}"
A=.claude/skills/amiberry/scripts/amiberry-session
OUT=build/dskblk/$NAME; mkdir -p "$OUT"
vasmm68k_mot -Fhunkexe -kick1hunks -quiet -o "$OUT/dskblk_probe" tests/dskblk_probe.s || { echo "vasm failed"; exit 2; }
ADF="$OUT/dskb_$(date +%s%N).adf"
printf 'df0:dskblk_probe\n' > "$OUT/startup"
xdftool "$ADF" create + format Probe ofs + boot install + makedir s + write "$OUT/startup" s/startup-sequence \
  + write "$OUT/dskblk_probe" dskblk_probe >/dev/null || { echo "xdftool failed"; exit 2; }
"$A" start --name "$NAME" --rom "$ROM" --adf "$ADF" >/dev/null || { echo "start failed"; exit 2; }
SES=build/amiberry/sessions/$NAME
"$A" wait-serial "$NAME" "DSKB END" "$TMO"; rc=$?
grep -a 'DSKB' "$SES/serial.log"
"$A" stop "$NAME" >/dev/null
[ $rc -eq 0 ] || { echo "no DSKB END"; exit 1; }
grep -aq 'DSKB HANDLER OK 00DFF000' "$SES/serial.log"
