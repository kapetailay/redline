#!/bin/bash
# Usage: measure.sh [speech] [video] [loud]   About a minute per clip; default is all three. LOUD. Needs volume at
# 100%. Any volume key press stops it at once. Recordings stay in the temporary folder printed at the start.
set -euo pipefail
[ $# -gt 0 ] || set -- speech video loud
for c; do case $c in speech|video|loud) ;; *) echo "unknown clip: $c"; exit 1;; esac; done
CLIPS="$*"
CONDITIONS=${CONDITIONS:-"off:off:0:0,0,0,0,0 simple24:1:24:0,0,0,0,0 current:3:24:0,0,0,0,0 previous:3:24:2,0,-1.5,0,0 hot:3:30:0,0,0,0,0 quieter3:3:24:0,0,0,0,-3"}
cd "$(dirname "$0")/.."; ROOT=$PWD; D=$(mktemp -d); echo "recordings: $D"
osascript -e 'output volume of (get volume settings)' | grep -qx 100 || { echo "Set volume to 100% first"; exit 1; }
echo "$CONDITIONS" > "$D/conditions"; BACKWARDS=$(echo $CONDITIONS | tr ' ' '\n' | tail -r)
steps() { for c in $CLIPS; do for k in $1; do IFS=: read -r name mode boost shape <<< "$k"; echo "$c.$name.$2 $mode $boost $D/clips/c_$c.wav 4 $shape"; done; done; }
ln -s "$ROOT/tools/clips" "$D/clips"   # plan files are space-separated, so avoid spaces in paths
{ steps "$CONDITIONS" 1; steps "$BACKWARDS" 2; } > "$D/plan.txt"
[ -z "${DRY:-}" ] || { cat "$D/plan.txt"; exit 0; }
: > "$D/log"; open -n -W --stdout "$D/log" build/Redline.app --args measure "$D/plan.txt" "$D"
grep -vE '^step' "$D/log"; grep -q '^DONE' "$D/log" || exit 1
grep '^step' "$D/log" | awk '{c+=$0 ~ /bad [^0]/} END{print "steps with bad audio callbacks:", c+0}'
python3 tools/analyze.py "$D" build/test fit.txt tools/clips $CLIPS
