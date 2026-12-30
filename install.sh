#!/bin/bash
# Builds, tests, then installs Redline in Applications. Keeps settings and permissions. Run again to update.
set -euo pipefail
cd "$(dirname "$0")"; ./build.sh; APP=/Applications/Redline.app
[ ! -e "$APP" ] || [ "$(defaults read "$APP/Contents/Info" CFBundleIdentifier)" = local.redline.test ] || { echo "$APP is a different app, not touching it"; exit 1; }
osascript -e 'tell application id "local.redline.test" to quit' >/dev/null 2>&1 || true
for _ in $(seq 20); do pgrep -x Redline >/dev/null || break; sleep 0.25; done
! pgrep -x Redline >/dev/null || { echo "Quit Redline first"; exit 1; }
ditto build/Redline.app "$APP"; codesign --verify --strict "$APP"; echo "installed in $APP"
