# qobuz-cover-wall

Build and self-check, which changes nothing:

    mkdir -p build && swiftc -O -o build/qobuz-cover-wall main.swift && build/qobuz-cover-wall --check

Render the picture for the playing track without touching the screen:
`build/qobuz-cover-wall --render <file.png>`, then open the PNG with Read.

The Bash tool's sandbox blocks the helper's own downloads, since URLSession ignores the sandbox's
proxy: `--check` and `--render` reach Apple and Qobuz only when run outside it. Apple's search
allows about 20 requests a minute, so a test over many albums waits 4 seconds between them.

Install or reinstall the LaunchAgent `local.qobuz-cover-wall`: `~/Projects/qobuz-cover-wall/install.sh`.
Logs: `~/Library/Logs/qobuz-cover-wall.log`. The display it draws on is `screencapture -x -D 2`
while the MacBook's own display is the main one.

Never change what Qobuz plays to test a track change: the user is listening. Test with a copy
instead: stop the agent with `launchctl bootout gui/$(id -u)/local.qobuz-cover-wall`, build a copy
of `main.swift` in the scratchpad whose `playerFile` points at a copy of `player-0.json`, run it,
change `trackId` in that copy, and run `install.sh` again afterwards. A copy whose
`qobuzBundleID` names no running app shows the hidden state.

The gradient was matched against a screenshot of Qobuz's full-screen player: read raw pixel
values, since `NSBitmapImageRep.colorAt` converts an untagged image and shifts them.
