#!/bin/bash
# Usage: soak.sh [minutes]   Fault tests, then an endurance run. Default 480 minutes (8 hours). Silent.
# Other apps are muted while it runs. Keeps the Mac awake; keep the lid open and power connected. Ctrl-C stops it.
set -euo pipefail
cd "$(dirname "$0")/.."; D=$(mktemp -d); LOG="$PWD/build/soak.log"; : > "$LOG"
ffmpeg -v error -f lavfi -i "anoisesrc=color=pink:r=48000:d=60:seed=7,volume=-52dB" -ac 2 -c:a pcm_s24le "$D/quiet.wav"
trap 'pkill -f "Redline stress $D/quiet.wav" || true; pkill -f "afplay $D/quiet.wav" || true' EXIT
echo "log: $LOG"
caffeinate -is open -n -W --stdout "$LOG" build/Redline.app --args stress "$D/quiet.wav" "${1:-480}" &
wait $!
cat "$LOG"; grep -q '^DONE' "$LOG"
