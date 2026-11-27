# qobuz-cover-wall

Shows the cover of the track the Qobuz desktop app plays across a Mac's external display, on a
gradient taken from the cover like the one in Qobuz's own full-screen player. It sits where the
wallpaper is, so every window on that display covers it, and you see it whenever the display is
otherwise empty.

## Get started

Paste this into Claude Code on a Mac with the Qobuz desktop app and an external display:

```text
clone https://github.com/zululima/qobuz-cover-wall into ~/Projects/qobuz-cover-wall, read its readme and claude.md and install it
```

## How it works

- The Qobuz desktop app (8.3.0, Electron 32) does not report its playback to macOS's Now Playing,
  so the helper reads Qobuz's own files in `~/Library/Application Support/Qobuz`. The queue is in
  `player-0.json`, which Qobuz rewrites on every change. While shuffle is on, the playing track is
  read from the shuffled order, as Qobuz's own code reads it.
- It finds the album of the playing track in Qobuz's database `qobuz.db`: in `L_Track`, where
  Qobuz caches each track it plays, and otherwise among the favourite tracks in `Collection_Item`.
- It downloads the cover at 1500 pixels, the `_max` size of Qobuz's image server, where the app
  itself shows at most 600. It keeps the last 200 covers in `~/Library/Caches/qobuz-cover-wall`,
  and without a network it uses the 600 pixel copy Qobuz keeps on disk.
- It draws the cover centred at 80% of the display's height. The gradient runs from a muted shade
  of the cover's most common colour at the top, at most 0.3 saturation and 0.53 lightness, to
  `#181818` at the bottom. For WannaCry by Ninajirachi that gives `#6385ab` at the top, where
  Qobuz's full-screen player shows `#6588aa`.
- Its window sits at the wallpaper's level on every Space of the first display that is not built
  in, so desktop icons and every window stay in front of it, and clicks go through to the desktop.
  A new cover fades in over 0.8 seconds.
- It checks the queue file once a second. It hides when Qobuz is not running, when Qobuz has no
  track or when no external display is connected. While Qobuz is paused the cover stays.

## Install

It needs Xcode or its command line tools, for `swiftc`. Clone the repository into `~/Projects`:

```zsh
git clone https://github.com/zululima/qobuz-cover-wall ~/Projects/qobuz-cover-wall
```

Then run the install script. It builds the binary into `~/.local/bin/qobuz-cover-wall` and starts
the LaunchAgent `local.qobuz-cover-wall`, which runs at every login. macOS asks for no permissions.

```zsh
~/Projects/qobuz-cover-wall/install.sh
```

## Check it

```zsh
~/.local/bin/qobuz-cover-wall --check
```

```zsh
tail -f ~/Library/Logs/qobuz-cover-wall.log
```

`--render <file>` writes the picture it would show for the playing track to a PNG file.

## Uninstall

The uninstall script stops the LaunchAgent and removes the binary and the cached covers.

```zsh
~/Projects/qobuz-cover-wall/uninstall.sh
```

## Limits

- It depends on Qobuz's file layout in 8.3.0: the queue file, the two database tables and the
  image server's address pattern. If an update changes any of them, the display shows the
  wallpaper again, and `--check` shows which step failed.
- When the playing track is in neither table, the previous cover stays, and the helper looks again
  every 2 seconds.
- Only the first external display gets the cover.

## Licence

The code is under the [GNU Affero General Public License 3.0 or later](LICENSE). This README and
`CLAUDE.md` are under [Creative Commons Attribution-ShareAlike 4.0](LICENSE-PROSE).
