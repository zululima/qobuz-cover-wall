# qobuz-cover-wall

Shows the cover of the track the Qobuz desktop app plays across a Mac's external display, on a
gradient taken from the cover like the one in Qobuz's own full-screen player. When the track has
an official music video on YouTube, the video plays there instead, muted and in time with what
Qobuz plays. It sits where the wallpaper is, so every window on that display covers it, and you
see it whenever the display is otherwise empty.

## How it works

- The Qobuz desktop app (8.3.0, Electron 32) does not report its playback to macOS's Now Playing,
  so the helper reads Qobuz's own files in `~/Library/Application Support/Qobuz`. The queue is in
  `player-0.json`, which Qobuz rewrites on every change. While shuffle is on, the playing track is
  read from the shuffled order, as Qobuz's own code reads it.
- It finds the album of the playing track in Qobuz's database `qobuz.db`: in `L_Track`, where
  Qobuz caches each track it plays, and otherwise among the favourite tracks in `Collection_Item`.
- It takes the cover from Apple Music, at up to 3000 pixels. Apple's iTunes Search API takes no
  ISRC and Qobuz keeps no barcode for most albums, so the helper finds the album by its title and
  artist, and prefers the one whose track count and release date match where Qobuz cached them.
  An album whose Qobuz id is all digits is that barcode, which Apple looks up directly. Of 12
  albums picked at random from one library, all 12 got the same artwork as on Qobuz.
- When Apple has no match, or Apple's cover is under 3000 pixels and Qobuz's is larger, it takes
  the `_max` size of Qobuz's image server, between 800 and 5000 pixels depending on the album,
  where the app itself shows at most 600. It keeps the last 200 covers in
  `~/Library/Caches/qobuz-cover-wall`, up to 4 MB each from Apple, and without a network it uses
  the 600 pixel copy Qobuz keeps on disk.
- It draws the cover centred at the display's full height. The gradient runs from a muted shade
  of the cover's most common colour at the top, at most 0.3 saturation and 0.53 lightness, to
  `#181818` at the bottom. For WannaCry by Ninajirachi that gives `#6385ab` at the top, where
  Qobuz's full-screen player shows `#6588aa`.
- Its window sits at the wallpaper's level on every Space of the first display that is not built
  in, so desktop icons and every window stay in front of it, and clicks go through to the desktop.
  A new cover fades in over 0.8 seconds.
- It checks the queue file once a second. It hides when Qobuz is not running, when Qobuz has no
  track or when no external display is connected. While Qobuz is paused the cover stays.

### Music videos

- For the playing track and the next three in the queue, one at a time and the playing one first,
  the helper searches YouTube with `yt-dlp` for the track's official music video. A video counts
  when it is on the artist's own channel, a VEVO channel or another channel YouTube has verified,
  its title names the artist and the track's title and version and says official video (or the
  channel is VEVO's), and its title has no word such as lyric, audio, visualizer, live or remix
  that the track's own title lacks.
- It then checks that the video holds the same recording. It downloads the sound of the album
  version from YouTube, found by the track's ISRC, and the sound of the video, and lines up their
  beats in 15 second windows. A video is kept when at least 60% of the windows match and at most
  five cuts are needed. A cut is where the video differs from the album version, such as an intro
  or a skit before the song goes on, and the helper notes how far the video is ahead of the track
  after each one. The Shelter video by Porter Robinson and Madeon is 49.2 seconds ahead of the
  track until 189.4 seconds into it and 68.4 seconds ahead from there.
- It downloads the picture only, at up to the display's height, in AV1 where the Mac decodes AV1
  in hardware and H.264 otherwise. It keeps up to 3 GB of videos in
  `~/Library/Caches/qobuz-cover-wall/videos`, dropping the one played longest ago first, and what it
  found for each track in `matches`. A track with no video is searched again after 30 days.
  Finding and checking a video took 33 to 37 seconds per track in testing, and a search with no
  official video about 3 seconds.
- The video plays muted where the cover was, from the position Qobuz writes to `player-0.json`
  about every 10 seconds and the play and pause lines in Qobuz's log. It is moved back in step when
  it is more than 0.15 seconds off. Where the video has no picture for that part of the track, such
  as after it ends, the cover shows. It stops while windows cover the whole display.

## Install

It needs Xcode or its command line tools, for `swiftc`. For the music videos it needs `yt-dlp`,
which Homebrew installs with Deno, the JavaScript runtime yt-dlp uses for YouTube. Without
`yt-dlp` the helper shows the covers alone.

```zsh
brew install yt-dlp
```

Clone the repository into `~/Projects`:

```zsh
git clone https://github.com/zululima/qobuz-cover-wall ~/Projects/qobuz-cover-wall
```

Then run the install script. It builds the binary into `~/.local/bin/qobuz-cover-wall` and starts
the LaunchAgent `local.qobuz-cover-wall`, which runs at every login. macOS asks for no permissions.

```zsh
~/Projects/qobuz-cover-wall/src/install.sh
```

## Check it

```zsh
~/.local/bin/qobuz-cover-wall --check
```

```zsh
tail -f ~/Library/Logs/qobuz-cover-wall.log
```

`--render <file>` writes the picture it would show for the playing track to a PNG file.
`--find-video [track id]` looks for the video of the playing track, or of the Qobuz track id
given, and keeps what it found. `--align <track audio> <video audio>` prints how two audio files
line up.

## Uninstall

The uninstall script stops the LaunchAgent and removes the binary and the cached covers and
videos.

```zsh
~/Projects/qobuz-cover-wall/src/uninstall.sh
```

## Limits

- It depends on Qobuz's file layout in 8.3.0: the queue file, the two database tables and the
  image server's address pattern. If an update changes any of them, the display shows the
  wallpaper again, and `--check` shows which step failed.
- When the playing track is in neither table, the previous cover stays, and the helper looks again
  every 2 seconds.
- Apple's search compares titles and artists only, so a release with the same title and artist
  can lend its cover. Apple allows about 20 searches a minute, and finding an album takes one to
  five. Past that limit, or without a connection to Apple, the display shows Qobuz's cover and the
  helper asks Apple again the next time the album plays.
- Only the first external display gets the cover.
- The videos depend on `yt-dlp` keeping up with YouTube whenever YouTube changes how it serves
  videos. Until `brew upgrade yt-dlp` brings a fix, searches or downloads fail and the covers
  show.
- Qobuz writes the position only about every 10 seconds and logs no seeks, so after a jump within
  a track the video follows within about 10 seconds.
- An artist's own upload that does not say official video in its title is passed over, since
  most such uploads are visualizers. NIHILISM BEGINS AT HOME and LOL OK by MUST DIE! have uploads
  like that and get the covers.
- Qobuz caches a queued track's details about two tracks ahead, so the third track ahead is
  prepared once Qobuz has cached it.
- The delay of the sound output, such as over Bluetooth, is not taken into account.

## Licence

The code is under the [GNU Affero General Public License 3.0 or later](LICENSE). This README and
`src/CLAUDE.md` are under [Creative Commons Attribution-ShareAlike 4.0](LICENSE-PROSE).
