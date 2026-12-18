#!/bin/zsh
# Builds qobuz-cover-wall and (re)starts it as a LaunchAgent for this user.
set -euo pipefail

here=${0:A:h}
label=local.qobuz-cover-wall
bin=$HOME/.local/bin/qobuz-cover-wall
plist=$HOME/Library/LaunchAgents/$label.plist
domain=gui/$(id -u)

mkdir -p "$here/build" "$HOME/.local/bin"
swiftc -O -o "$here/build/qobuz-cover-wall" "$here/main.swift" "$here/video.swift"

launchctl bootout "$domain/$label" 2>/dev/null || true
# bootout returns before the old agent is gone, and a bootstrap until then fails with error 5.
for _ in {1..50}; do
  launchctl print "$domain/$label" >/dev/null 2>&1 || break
  sleep 0.1
done
install -m 755 "$here/build/qobuz-cover-wall" "$bin"

cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$label</string>
  <key>ProgramArguments</key>
  <array>
    <string>$bin</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>10</integer>
  <key>StandardErrorPath</key>
  <string>$HOME/Library/Logs/qobuz-cover-wall.log</string>
</dict>
</plist>
EOF

launchctl bootstrap "$domain" "$plist"
echo "installed $bin and started $label"
