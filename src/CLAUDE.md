# qobuz-cover-wall

Build and self-check, which changes nothing:

    mkdir -p src/build && swiftc -O -o src/build/qobuz-cover-wall src/main.swift src/video.swift && src/build/qobuz-cover-wall --check

Render the picture for the playing track without touching the screen:
`src/build/qobuz-cover-wall --render <file.png>`, then open the PNG with Read.

The Bash tool's sandbox blocks the helper's own downloads, since URLSession ignores the sandbox's
proxy: `--check` and `--render` reach Apple and Qobuz only when run outside it. Apple's search
allows about 20 requests a minute, so a test over many albums waits 4 seconds between them.

The sandbox also blocks macOS's audio decoding service, so `AVAudioFile` fails with `'fmt?'` and
`--align` prints "could not read the audio" inside it, and it blocks yt-dlp's downloads. Run
`--find-video <track id>` and `--align <track audio> <video audio>` outside it. A test of the
alignment needs no YouTube: cut a few seconds of another song into a copy of a track's audio with
ffmpeg, and `--align` should report one cut at that place with the inserted length as the lead.
Porter Robinson's Look at the Sky (411284087) and Cheerleader (279295184) have official videos;
the remix Lionhearted (Arty Remix) (17960388) has none.

Install or reinstall the LaunchAgent `local.qobuz-cover-wall`: `~/Projects/qobuz-cover-wall/src/install.sh`.
Logs: `~/Library/Logs/qobuz-cover-wall.log`. The display it draws on is `screencapture -x -D 2`
while the MacBook's own display is the main one.

Never change what Qobuz plays to test a track change: the user is listening. Test with a copy
instead: stop the agent with `launchctl bootout gui/$(id -u)/local.qobuz-cover-wall`, build a copy
of `main.swift` in the scratchpad whose `playerFile` points at a copy of `player-0.json`, run it,
change `trackId` in that copy, and run `install.sh` again afterwards. A copy whose
`qobuzBundleID` names no running app shows the hidden state. To test a video's sync, rewrite
`player.data.position.value` and `.timestamp` in the copy every few seconds as Qobuz would, since
the helper takes a position older than 25 seconds with no later log line as stopped. Compare a
screenshot with frames that ffmpeg takes from the cached video at the expected time and around it;
a slow pan matches poorly by PSNR, so look at the frames there.

The gradient was matched against a screenshot of Qobuz's full-screen player: read raw pixel
values, since `NSBitmapImageRep.colorAt` converts an untagged image and shifts them.
