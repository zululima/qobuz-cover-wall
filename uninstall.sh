#!/bin/zsh
# Stops the LaunchAgent and removes what install.sh and the helper put in place.
set -uo pipefail

label=local.qobuz-cover-wall
launchctl bootout "gui/$(id -u)/$label" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/$label.plist" "$HOME/.local/bin/qobuz-cover-wall"
rm -rf "$HOME/Library/Caches/qobuz-cover-wall"
echo "removed $label and its cached covers and videos"
