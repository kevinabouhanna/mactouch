#!/bin/bash
# Put a new build over the MacTouch.app that starts itself at login (Start at Login in its menu), and
# check it runs again. install.sh and Homebrew have their own ways to update.
#   ./update.sh [build/MacTouch.app] [/Applications/MacTouch.app]
# The files are replaced inside the app's folder: macOS follows the folder, and a login item whose
# folder was deleted no longer starts ("No such process", exit code 78).
set -euo pipefail
cd "$(dirname "$0")"
NEW=${1:-build/MacTouch.app} APP=${2:-/Applications/MacTouch.app}
[ -x "$NEW/Contents/MacOS/MacTouch" ] && [ -d "$APP" ] || { echo "no build at $NEW, or no app at $APP" >&2; exit 2; }
rsync -a --delete "$NEW/" "$APP/"
running() { launchctl list local.mactouch.agent 2>/dev/null | grep -q '"PID"'; }
for _ in 1 2 3; do
    "$APP/Contents/MacOS/MacTouch" --renew-login-item
    sleep 6
    if running; then echo "MacTouch is updated and running"; exit 0; fi
done
echo "MacTouch is not running: open it from $APP" >&2
exit 1
