#!/usr/bin/env bash
# tests/reqpen_probe.sh - harness for tests/reqpen_probe.s (issue #48: pens of dos's requester on a custom screen).
# DF0: scratch OFS disk whose startup-sequence runs the probe. The requester is captured (req.png in the session
# directory), then answered Cancel with left Amiga + B. tests/reqpen_check.py maps the capture's colours back to pens.
# Usage: tests/reqpen_probe.sh <rom> <session name> [a|s|b] [timeout s, default 180]
# RQPN_ANALYSIS=1 starts the session with --analysis (Commodore ROM, analysis agents only; directory analysis/).
set -u
ROM="${1:?rom}"; NAME="${2:?session name}"; CASE="${3:-a}"; TMO="${4:-180}"
A=.claude/skills/amiberry/scripts/amiberry-session
OUT=build/reqpen/$NAME; mkdir -p "$OUT"   # one directory per session: parallel runs do not share files
vasmm68k_mot -Fhunkexe -kick1hunks -quiet -o "$OUT/reqpen_probe" tests/reqpen_probe.s || { echo "vasm failed"; exit 2; }
ADF="$OUT/reqpen_$(date +%s%N).adf"
printf 'df0:reqpen_probe %s\n' "$CASE" > "$OUT/startup"
xdftool "$ADF" create + format Probe ofs + boot install + makedir s + write "$OUT/startup" s/startup-sequence \
  + write "$OUT/reqpen_probe" reqpen_probe >/dev/null || { echo "xdftool failed"; exit 2; }
if [ "${RQPN_ANALYSIS:-0}" = 1 ]; then MODE=(--analysis); SES=build/amiberry/analysis/$NAME
else MODE=(); SES=build/amiberry/sessions/$NAME; fi
"$A" start --name "$NAME" --rom "$ROM" --adf "$ADF" "${MODE[@]}" >/dev/null || { echo "start failed"; exit 2; }
if "$A" wait-serial "$NAME" "RQPN REQ" "$TMO"; then
  sleep 4
  "$A" shot "$NAME" req.png --via ipc
  printf 'down:66 wait:100\nkey:35 wait:100\nup:66\n' | "$A" input "$NAME" - >/dev/null
fi
"$A" wait-serial "$NAME" "RQPN END" 60; rc=$?
grep -a 'RQPN' "$SES/serial.log"
"$A" stop "$NAME" >/dev/null
[ $rc -eq 0 ] || { echo "no RQPN END"; exit 1; }
HR=""; [ "$CASE" = b ] && HR=hires
[ -f "$SES/req.png" ] && python3 -I tests/reqpen_check.py "$SES/req.png" $HR
