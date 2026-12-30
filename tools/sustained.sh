#!/bin/bash
# LOUD, about 3 minutes. Plays loud music through Redline at +24 dB and tracks whether the speaker level sags over time.
set -euo pipefail
cd "$(dirname "$0")/.."; ROOT=$PWD; D=$(mktemp -d); echo "recordings: $D"; ln -s "$ROOT/tools/clips" "$D/clips"
osascript -e 'output volume of (get volume settings)' | grep -qx 100 || { echo "Set volume to 100% first"; exit 1; }
for i in $(seq 1 34); do echo "loud.$i.1 3 24 $D/clips/c_loud.wav 4"; done > "$D/plan.txt"
: > "$D/log"; open -n -W --stdout "$D/log" build/Redline.app --args measure "$D/plan.txt" "$D"
grep -vE '^step' "$D/log"; grep -q '^DONE' "$D/log" || exit 1
python3 - "$D" <<'P'
import sys, subprocess, numpy as np
D = sys.argv[1]; src = open('tools/analyze.py').read().split('# Conditions')[0].replace('rec, test, fit, clips = sys.argv[1:5]', ''); exec(src)
subprocess.run(['ffmpeg', '-v', 'error', '-y', '-i', 'tools/clips/c_loud.wav', '-f', 'f32le', D+'/s'], check=True); subprocess.run(['build/test', 'render', '3', '24', 'fit.txt', D+'/s', D+'/r'], check=True)
ref = np.fromfile(D+'/r', np.float32).reshape(-1, 2).mean(1); L = []
for i in range(1, 35):
    x = np.fromfile(f'{D}/loud.{i}.1.f32', np.float32); k, s = match(ref, x); L.append(coherent_dba(ref, x, k) if s >= LIMIT else np.nan)
L = np.array(L)-np.nanmean(L[:3]); print('level against the first 15 s, dB, every 5 s:', np.round(L, 1)); print(f'last 30 s: {np.nanmean(L[-6:]):+.1f} dB')
P
