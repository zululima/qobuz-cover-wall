import AVFoundation
import AppKit
import Foundation
import ImageIO
import SQLite3

let qobuzBundleID = "com.qobuz.desktop"
let qobuzDir = NSHomeDirectory() + "/Library/Application Support/Qobuz"
let playerFile = qobuzDir + "/player-0.json"
let databaseFile = qobuzDir + "/qobuz.db"
let cacheDir = NSHomeDirectory() + "/Library/Caches/qobuz-cover-wall"
let keptCovers = 200
let pollInterval: TimeInterval = 1
let coverShare: CGFloat = 1
let fadeDuration: CFTimeInterval = 0.8
// Qobuz's full-screen player fades from a muted shade of the cover's main colour at the top to
// this grey at the bottom, in a straight line. For WannaCry it showed #6588aa: hue 210, saturation
// 0.30, lightness 0.53.
let topSaturation: Float = 0.3
let topLightness: ClosedRange<Float> = 0.25...0.53
let bottomGrey: Float = 0x18
let appleCoverSize = 3000
// Videos are found and downloaded for this many tracks after the playing one.
let preparedAhead = 3
let storefront = (Locale.current.region?.identifier ?? "US").lowercased()

func say(_ message: String) {
    let stamp = ISO8601DateFormatter.string(
        from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime])
    FileHandle.standardError.write("\(stamp) \(message)\n".data(using: .utf8)!)
}

func qobuzRunning() -> Bool {
    !NSRunningApplication.runningApplications(withBundleIdentifier: qobuzBundleID).isEmpty
}

// Qobuz rewrites this file on every change to its queue. While shuffle is on, currentIndex points
// into shuffledItems instead of items, as getCurrentTrackId in Qobuz's bundle.js reads it.
// The playing track comes first, then the ones queued after it.
func queuedTrackIDs(ahead: Int = 0) -> [Int] {
    guard let data = FileManager.default.contents(atPath: playerFile),
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let queue = (root["playqueue"] as? [String: Any])?["data"] as? [String: Any],
        let index = queue["currentIndex"] as? Int
    else { return [] }
    let shuffled = queue["shuffled"] as? Bool ?? false
    let items = queue[shuffled ? "shuffledItems" : "items"] as? [[String: Any]] ?? []
    guard items.indices.contains(index) else { return [] }
    return items[index...].prefix(ahead + 1).compactMap { $0["trackId"] as? Int }
}

func currentTrackID() -> Int? { queuedTrackIDs().first }

struct Album {
    let id: String
    let title: String
    let version: String
    // The album's artist where Qobuz cached one, then the track's.
    let artists: [String]
    // 0 and "" where Qobuz cached none, as it does for about half of L_Track.
    let tracks: Int
    let date: String
}

// Qobuz caches each track it plays in L_Track and keeps favourite tracks in Collection_Item.
func album(of track: Int) -> Album? {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open_v2(databaseFile, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        return nil
    }
    sqlite3_busy_timeout(db, 500)
    for sql in [
        """
        SELECT album_id, json_extract(data, '$.album.title'), json_extract(data, '$.album.version'),
          json_extract(data, '$.album.artist.name'), json_extract(data, '$.performer.name'),
          json_extract(data, '$.album.tracks_count'),
          json_extract(data, '$.album.release_date_original')
        FROM L_Track WHERE track_id = ?1
        """,
        """
        SELECT release_id, release_name, release_version, NULL, trim(artists_names), NULL, NULL
        FROM Collection_Item WHERE item_type = 'track' AND item_id = ?1
        """,
    ] {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { continue }
        sqlite3_bind_int64(statement, 1, Int64(track))
        guard sqlite3_step(statement) == SQLITE_ROW else { continue }
        func text(_ column: Int32) -> String {
            sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
        }
        let id = text(0)
        if id.isEmpty { continue }
        return Album(
            id: id, title: text(1), version: text(2),
            artists: [text(3), text(4)].filter { !$0.isEmpty && $0 != "Unknown" },
            tracks: Int(sqlite3_column_int64(statement, 5)), date: text(6))
    }
    return nil
}

// The app itself loads covers of at most 600 pixels; the same server has 1500 under _max.
func coverURL(_ album: String) -> URL? {
    let chars = Array(album)
    guard chars.count >= 4 else { return nil }
    let last = String(chars[(chars.count - 2)...])
    let before = String(chars[(chars.count - 4)..<(chars.count - 2)])
    return URL(string: "https://static.qobuz.com/images/covers/\(last)/\(before)/\(album)_max.jpg")
}

func image(from data: Data) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
}

func image(atPath path: String) -> CGImage? {
    FileManager.default.contents(atPath: path).flatMap(image(from:))
}

func fetch(_ url: URL) -> (data: Data?, response: HTTPURLResponse?) {
    var result: (Data?, HTTPURLResponse?) = (nil, nil)
    let done = DispatchSemaphore(value: 0)
    var request = URLRequest(url: url)
    request.timeoutInterval = 15
    URLSession(configuration: .ephemeral).dataTask(with: request) { data, response, error in
        let response = response as? HTTPURLResponse
        let status = response?.statusCode ?? 0
        if status == 200 {
            result = (data, response)
        } else {
            result = (nil, response)
            say("could not download \(url): \(error?.localizedDescription ?? "status \(status)")")
        }
        done.signal()
    }.resume()
    done.wait()
    return result
}

func download(_ url: URL) -> Data? { fetch(url).data }

// Apple allows about 20 searches a minute: https://performance-partners.apple.com/search-api
var appleQuietUntil = Date.distantPast

// nil when Apple could not be asked, [] when it found nothing.
func itunes(_ endpoint: String, _ query: [(String, String)]) -> [[String: Any]]? {
    guard Date() >= appleQuietUntil else { return nil }
    var parts = URLComponents(string: "https://itunes.apple.com/\(endpoint)")!
    parts.queryItems = (query + [("country", storefront)]).map {
        URLQueryItem(name: $0.0, value: $0.1)
    }
    // Apple reads a + left in the query as a space.
    parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(
        of: "+", with: "%2B")
    let (data, response) = fetch(parts.url!)
    if let response, [403, 429].contains(response.statusCode) {
        let wait = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 60
        appleQuietUntil = Date().addingTimeInterval(wait)
    }
    guard let data, let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    return root["results"] as? [[String: Any]] ?? []
}

// Lowercase words without accents, so Qobuz's "Bangarang EP" starts with Apple's "Bangarang".
func words(_ text: String) -> [String] {
    text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
}

func score(_ result: [String: Any], for album: Album) -> Int? {
    guard result["wrapperType"] as? String == "collection",
        var name = result["collectionName"] as? String,
        let artist = result["artistName"] as? String
    else { return nil }
    let theirs = words(artist).joined()
    guard
        album.artists.contains(where: {
            let ours = words($0).joined()
            return !ours.isEmpty && !theirs.isEmpty
                && (theirs.contains(ours) || ours.contains(theirs))
        })
    else { return nil }
    for suffix in [" - Single", " - EP"] where name.hasSuffix(suffix) {
        name.removeLast(suffix.count)
    }
    let apple = words(name), title = words(album.title)
    guard !apple.isEmpty, !title.isEmpty else { return nil }
    var points: Int
    if apple == words(album.title + " " + album.version) {
        points = 4
    } else if apple == title {
        points = 3
    } else if apple.starts(with: title) || title.starts(with: apple) {
        points = 1
    } else {
        return nil
    }
    if album.tracks > 0, result["trackCount"] as? Int == album.tracks { points += 2 }
    if !album.date.isEmpty, (result["releaseDate"] as? String)?.hasPrefix(album.date) == true {
        points += 2
    }
    return points
}

func artwork(_ result: [String: Any]) -> URL? {
    guard let small = result["artworkUrl100"] as? String, let url = URL(string: small) else {
        return nil
    }
    // Apple sends a cover at the size asked for, or at its own size when that is smaller.
    return url.deletingLastPathComponent().appendingPathComponent(
        "\(appleCoverSize)x\(appleCoverSize)bb.jpg")
}

func bestArtwork(_ results: [[String: Any]], _ album: Album) -> URL? {
    let scored = results.compactMap { result in score(result, for: album).map { (result, $0) } }
    return scored.max { $0.1 < $1.1 }.flatMap { artwork($0.0) }
}

enum AppleCover {
    case found(URL)
    case missing
    case unasked
}

// The iTunes Search API takes no ISRC and Qobuz keeps no barcode, so the album is found by its
// title and artist. An album id of digits only is its barcode, which Apple looks up directly.
func appleCover(_ album: Album) -> AppleCover {
    if album.id.allSatisfy({ $0.isASCII && $0.isNumber }) {
        guard let results = itunes("lookup", [("upc", album.id), ("entity", "album")]) else {
            return .unasked
        }
        if let hit = results.first(where: { $0["wrapperType"] as? String == "collection" }),
            let url = artwork(hit)
        {
            return .found(url)
        }
    }
    guard
        let byTitle = itunes(
            "search",
            [("term", album.title), ("entity", "album"), ("attribute", "albumTerm"),
             ("limit", "50")])
    else { return .unasked }
    if let url = bestArtwork(byTitle, album) { return .found(url) }
    // The title search ranks by popularity, so an artist's lesser albums are only in their list.
    guard let artist = album.artists.first,
        let people = itunes(
            "search",
            [("term", artist), ("entity", "musicArtist"), ("attribute", "artistTerm"),
             ("limit", "5")])
    else { return .unasked }
    let namesakes = people.filter { words($0["artistName"] as? String ?? "") == words(artist) }
    for person in namesakes.prefix(2) {
        guard let id = person["artistId"] as? Int else { continue }
        guard
            let albums = itunes(
                "lookup", [("id", String(id)), ("entity", "album"), ("limit", "200")])
        else { return .unasked }
        if let url = bestArtwork(albums, album) { return .found(url) }
    }
    return .missing
}

// Blocks, so the wall calls it off the main thread.
func fetchCover(_ album: Album) -> CGImage? {
    let cached = cacheDir + "/\(album.id).jpg"
    if let cover = image(atPath: cached) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: cached)
        return cover
    }
    var best: (data: Data, image: CGImage, from: String)?
    var settled = true
    switch appleCover(album) {
    case .found(let url):
        if let data = download(url), let cover = image(from: data) {
            best = (data, cover, "Apple")
        } else {
            settled = false
        }
    case .missing:
        break
    case .unasked:
        settled = false
    }
    if (best?.image.width ?? 0) < appleCoverSize, let url = coverURL(album.id),
        let data = download(url), let cover = image(from: data),
        cover.width > (best?.image.width ?? 0)
    {
        best = (data, cover, "Qobuz")
    }
    guard let best else {
        return image(atPath: qobuzDir + "/tmp/Assets/\(album.id)/large_cover.png")
    }
    say("cover of album \(album.id) from \(best.from), \(best.image.width) px")
    // Qobuz's cover is not kept while Apple could not be asked, so the next play asks again.
    if settled {
        try? FileManager.default.createDirectory(
            atPath: cacheDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: cached, contents: best.data)
    }
    return best.image
}

func pruneCache() {
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: cacheDir) else { return }
    let files = names.filter { $0.hasSuffix(".jpg") }.map { cacheDir + "/" + $0 }.sorted {
        let a = (try? fm.attributesOfItem(atPath: $0)[.modificationDate]) as? Date ?? .distantPast
        let b = (try? fm.attributesOfItem(atPath: $1)[.modificationDate]) as? Date ?? .distantPast
        return a > b
    }
    for file in files.dropFirst(keptCovers) { try? fm.removeItem(atPath: file) }
}

// The average of the most common colour on a 48 x 48 copy, with each channel cut to 3 bits.
func mainColor(of cover: CGImage) -> [Float] {
    let side = 48
    guard
        let ctx = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return [0x40, 0x40, 0x40] }
    ctx.interpolationQuality = .medium
    ctx.draw(cover, in: CGRect(x: 0, y: 0, width: side, height: side))
    let pixels = ctx.data!.bindMemory(to: UInt8.self, capacity: side * side * 4)
    var counts = [Int: (n: Int, r: Int, g: Int, b: Int)]()
    for i in stride(from: 0, to: side * side * 4, by: 4) {
        let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
        let key = (r >> 5) << 6 | (g >> 5) << 3 | (b >> 5)
        let old = counts[key] ?? (0, 0, 0, 0)
        counts[key] = (old.n + 1, old.r + r, old.g + g, old.b + b)
    }
    let top = counts.values.max { $0.n < $1.n }!
    return [top.r, top.g, top.b].map { Float($0) / Float(top.n) }
}

func muted(_ rgb: [Float]) -> [Float] {
    let c = rgb.map { $0 / 255 }
    let high = c.max()!, low = c.min()!, l = (high + low) / 2, d = high - low
    var h: Float = 0
    if d > 0 {
        if high == c[0] {
            h = (c[1] - c[2]) / d + (c[1] < c[2] ? 6 : 0)
        } else if high == c[1] {
            h = (c[2] - c[0]) / d + 2
        } else {
            h = (c[0] - c[1]) / d + 4
        }
        h /= 6
    }
    let s0 = d == 0 ? 0 : d / (1 - abs(2 * l - 1))
    let s = min(s0, topSaturation)
    let l2 = min(max(l, topLightness.lowerBound), topLightness.upperBound)
    let q = l2 < 0.5 ? l2 * (1 + s) : l2 + s - l2 * s
    let p = 2 * l2 - q
    func channel(_ t0: Float) -> Float {
        let t = t0 < 0 ? t0 + 1 : (t0 > 1 ? t0 - 1 : t0)
        if t < 1 / 6 { return p + (q - p) * 6 * t }
        if t < 1 / 2 { return q }
        if t < 2 / 3 { return p + (q - p) * (2 / 3 - t) * 6 }
        return p
    }
    return [channel(h + 1 / 3), channel(h), channel(h - 1 / 3)].map { $0 * 255 }
}

// The gradient is drawn by hand with a 4 x 4 Bayer dither, since an 8-bit gradient this tall
// shows bands.
func render(_ cover: CGImage, width: Int, height: Int) -> CGImage? {
    guard
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    let top = muted(mainColor(of: cover))
    let bayer: [Float] = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5].map {
        ($0 + 0.5) / 16
    }
    let pixels = ctx.data!.bindMemory(to: UInt8.self, capacity: width * height * 4)
    for y in 0..<height {
        let t = height > 1 ? Float(y) / Float(height - 1) : 0
        let row = top.map { $0 + (bottomGrey - $0) * t }
        for x in 0..<width {
            let threshold = bayer[(y & 3) * 4 + (x & 3)]
            let i = (y * width + x) * 4
            for c in 0..<3 {
                let value = row[c]
                pixels[i + c] = UInt8(min(255, max(0, (value - 0.5 + threshold).rounded())))
            }
            pixels[i + 3] = 255
        }
    }
    let w = CGFloat(width), h = CGFloat(height)
    let side = (min(w, h) * coverShare).rounded()
    let rect = CGRect(x: ((w - side) / 2).rounded(), y: ((h - side) / 2).rounded(),
                      width: side, height: side)
    let path = CGPath(rect: rect, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -side * 0.01), blur: side * 0.05,
                  color: CGColor(gray: 0, alpha: 0.35))
    ctx.addPath(path)
    ctx.setFillColor(gray: 0, alpha: 1)
    ctx.fillPath()
    ctx.restoreGState()
    ctx.addPath(path)
    ctx.clip()
    ctx.interpolationQuality = .high
    ctx.draw(cover, in: rect)
    return ctx.makeImage()
}

func externalScreen() -> NSScreen? {
    NSScreen.screens.first {
        guard let number = $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
            as? NSNumber
        else { return false }
        return CGDisplayIsBuiltin(number.uint32Value) == 0
    }
}

final class Wall: NSObject {
    let window: NSWindow
    var playerStamp: Date?
    var wantedTrack: Int?
    var shownTrack: Int?
    var shownAlbum: String?
    var loadingTrack: Int?
    var cover: CGImage?
    var nextTry = Date.distantPast
    var lastState = ""
    var queued = [Int]()
    var sample: PositionSample?
    let player = AVPlayer()
    let videoLayer = AVPlayerLayer()
    var videoTrack: Int?
    var match: Match?
    var loadAfter = Date.distantPast
    var syncedAt = Date.distantPast
    // Tracks whose video is still to be looked for, done one at a time, the playing one first.
    var unprepared = Set<Int>()
    var preparing: Int?
    var retryAt = [Int: Date]()
    var settled = Set<Int>()
    let videoQueue = DispatchQueue(label: "qobuz-cover-wall.videos", qos: .utility)

    override init() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: .borderless,
            backing: .buffered, defer: false)
        // At the wallpaper's level every window, and the desktop icons, stay in front of it.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        let view = NSView()
        view.wantsLayer = true
        view.layer!.contentsGravity = .resize
        window.contentView = view
        player.isMuted = true
        player.automaticallyWaitsToMinimizeStalling = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.allowsExternalPlayback = false
        player.actionAtItemEnd = .pause
        videoLayer.player = player
        videoLayer.videoGravity = .resizeAspect
        videoLayer.backgroundColor = .black
        videoLayer.opacity = 0
        view.layer!.addSublayer(videoLayer)
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        // A video under windows that cover the whole display is paused, which saves its decoding.
        NotificationCenter.default.addObserver(
            self, selector: #selector(occlusionChanged),
            name: NSWindow.didChangeOcclusionStateNotification, object: window)
        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            self?.tick()
        }
        timer.tolerance = 0.3
        RunLoop.main.add(timer, forMode: .common)
        tick()
    }

    func note(_ state: String) {
        if state != lastState { say(state) }
        lastState = state
    }

    func hide(_ reason: String) {
        if window.isVisible { window.orderOut(nil) }
        note(reason)
    }

    func tick() {
        defer { updateVideo() }
        guard qobuzRunning() else {
            playerStamp = nil
            return hide("hidden: Qobuz is not running")
        }
        let stamp = (try? FileManager.default.attributesOfItem(atPath: playerFile))?[
            .modificationDate] as? Date
        if stamp != playerStamp {
            playerStamp = stamp
            queued = queuedTrackIDs(ahead: preparedAhead)
            wantedTrack = queued.first
            sample = positionSample()
        }
        guard let wanted = wantedTrack else { return hide("hidden: Qobuz has no track") }
        if wanted == shownTrack {
            if !window.isVisible { redraw(fade: false) }
            return
        }
        guard loadingTrack == nil, Date() >= nextTry else { return }
        guard let album = album(of: wanted) else {
            nextTry = Date().addingTimeInterval(2)
            return note("track \(wanted) has no album in Qobuz's database yet")
        }
        if album.id == shownAlbum, cover != nil {
            shownTrack = wanted
            if !window.isVisible { redraw(fade: false) }
            return note("track \(wanted), album \(album.id)")
        }
        loadingTrack = wanted
        DispatchQueue.global(qos: .utility).async {
            let image = fetchCover(album)
            DispatchQueue.main.async { self.loaded(image, track: wanted, album: album.id) }
        }
    }

    func loaded(_ image: CGImage?, track: Int, album: String) {
        loadingTrack = nil
        guard let image else {
            nextTry = Date().addingTimeInterval(30)
            return note("no cover for album \(album); trying again in 30 s")
        }
        cover = image
        shownAlbum = album
        shownTrack = track
        note("track \(track), album \(album), cover \(image.width) px")
        redraw(fade: true)
    }

    @objc func screensChanged() {
        if cover != nil, wantedTrack == shownTrack, qobuzRunning() { redraw(fade: false) }
    }

    @objc func occlusionChanged() { syncVideo() }

    func updateVideo() {
        guard window.isVisible, qobuzRunning(), let track = wantedTrack, ytdlp != nil else {
            return hideVideo(unload: true)
        }
        for id in queued where !settled.contains(id) && id != preparing {
            if savedMatch(id) != nil {
                settled.insert(id)
                unprepared.remove(id)
            } else if Date() >= retryAt[id] ?? .distantPast {
                unprepared.insert(id)
            }
        }
        prepareNext()
        if videoTrack != track {
            hideVideo()
            videoTrack = track
            match = nil
            // The last track's video fades out before this one's is loaded in its place.
            loadAfter = Date().addingTimeInterval(fadeDuration)
        }
        if match == nil {
            guard Date() >= loadAfter, let found = savedMatch(track) else {
                settled.remove(track)
                return hideVideo()
            }
            match = found
            if let id = found.video {
                try? FileManager.default.setAttributes(
                    [.modificationDate: Date()], ofItemAtPath: videoFile(id))
                player.replaceCurrentItem(with: AVPlayerItem(url: URL(fileURLWithPath: videoFile(id))))
                note("track \(track), video \(id) \"\(found.title ?? "")\"")
            } else {
                player.replaceCurrentItem(with: nil)
            }
            syncedAt = .distantPast
        }
        syncVideo()
    }

    func prepareNext() {
        unprepared.formIntersection(queued)
        guard preparing == nil, let id = queued.first(where: unprepared.contains) else { return }
        preparing = id
        unprepared.remove(id)
        let height = externalScreen().map { Int($0.frame.height * $0.backingScaleFactor) } ?? 1440
        videoQueue.async {
            let known = track(id)
            let found = known.flatMap { findVideo(for: $0, height: height) }
            if let found { save(found, for: id) }
            DispatchQueue.main.async {
                self.preparing = nil
                if found == nil {
                    // A track Qobuz has not cached yet is there soon; YouTube may take longer.
                    let firstTry = self.retryAt[id] == nil
                    self.retryAt[id] = Date().addingTimeInterval(known == nil ? 20 : 300)
                    if known == nil, firstTry {
                        self.note("track \(id) is not in Qobuz's database yet")
                    }
                }
                self.updateVideo()
            }
        }
    }

    // Keeps the video at the place Qobuz plays, shifted by how the video is cut, and shows the
    // cover where the video has no picture for that part of the track.
    func syncVideo() {
        guard let match, match.video != nil, let item = player.currentItem,
            item.status == .readyToPlay, let sample
        else { return hideVideo() }
        let clock = qobuzClock(sample, statusChanges())
        let target = clock.seconds + match.alignment.offset(at: clock.seconds)
        let length = item.duration.seconds
        guard target >= 0, !length.isFinite || target < length - 0.5 else { return hideVideo() }
        if !clock.playing || !window.occlusionState.contains(.visible) {
            if player.rate != 0 { player.pause() }
            if abs(player.currentTime().seconds - target) > 0.1 {
                player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                            toleranceBefore: .zero, toleranceAfter: .zero)
            }
        } else {
            let drift = player.currentTime().seconds - target
            if player.rate == 0 || (abs(drift) > 0.15 && Date().timeIntervalSince(syncedAt) > 3) {
                if player.rate != 0 { say(String(format: "video was %+.2f s off; synced again", drift)) }
                // A start a moment ahead gives the player time to have the frame ready.
                let lead = 0.3
                let host = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()),
                                     CMTime(seconds: lead, preferredTimescale: 1_000_000))
                player.setRate(1, time: CMTime(seconds: target + lead, preferredTimescale: 600),
                               atHostTime: host)
                syncedAt = Date()
            }
        }
        if videoLayer.isReadyForDisplay { setVideoOpacity(1) }
    }

    func hideVideo(unload: Bool = false) {
        setVideoOpacity(0)
        if player.rate != 0 { player.pause() }
        if unload, player.currentItem != nil {
            player.replaceCurrentItem(with: nil)
            videoTrack = nil
            match = nil
        }
    }

    func setVideoOpacity(_ opacity: Float) {
        guard videoLayer.opacity != opacity else { return }
        CATransaction.begin()
        CATransaction.setAnimationDuration(fadeDuration)
        videoLayer.opacity = opacity
        CATransaction.commit()
    }

    func redraw(fade: Bool) {
        guard let cover else { return }
        guard let screen = externalScreen() else { return hide("hidden: no external display") }
        let scale = screen.backingScaleFactor
        let frame = screen.frame
        guard
            let picture = render(
                cover, width: Int(frame.width * scale), height: Int(frame.height * scale))
        else { return }
        let layer = window.contentView!.layer!
        if fade, window.isVisible {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = fadeDuration
            layer.add(transition, forKey: "fade")
        }
        window.setFrame(frame, display: false)
        layer.contentsScale = scale
        layer.contents = picture
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = layer.bounds
        CATransaction.commit()
        window.orderFront(nil)
    }
}

func check() {
    print("Qobuz running: \(qobuzRunning() ? "yes" : "no")")
    guard let track = currentTrackID() else { return print("Track: none in \(playerFile)") }
    print("Track: \(track)")
    guard let album = album(of: track) else {
        return print("Album: not in Qobuz's database")
    }
    print("Album: \(album.id), \(album.title) by \(album.artists.first ?? "no artist")")
    switch appleCover(album) {
    case .found(let url): print("Apple cover: \(url.absoluteString)")
    case .missing: print("Apple cover: none found")
    case .unasked: print("Apple cover: could not ask Apple")
    }
    print("Qobuz cover: \(coverURL(album.id)?.absoluteString ?? "no address")")
    let cached = FileManager.default.fileExists(atPath: cacheDir + "/\(album.id).jpg")
    print("Cached: \(cached ? "yes" : "no")")
    if let sample = positionSample() {
        let clock = qobuzClock(sample, statusChanges())
        print(String(format: "Position: %.1f s, %@", clock.seconds,
                     clock.playing ? "playing" : "paused"))
    }
    print("yt-dlp: \(ytdlp ?? "not found")")
    if let match = savedMatch(track) {
        if let video = match.video {
            let leads = match.offsets.map { String(format: "%+.2f s", $0) }.joined(separator: ", ")
            print("Video: https://www.youtube.com/watch?v=\(video) \"\(match.title ?? "")\", "
                  + "\(match.note), video leads by \(leads)")
        } else {
            print("Video: none, \(match.note)")
        }
    } else {
        print("Video: not looked for yet")
    }
    if let screen = externalScreen() {
        print("Display: \(screen.localizedName), \(Int(screen.frame.width)) x "
              + "\(Int(screen.frame.height)) points at scale \(Int(screen.backingScaleFactor))")
    } else {
        print("Display: no external display")
    }
}

func renderCurrent(to path: String) -> Bool {
    guard let track = currentTrackID(), let album = album(of: track),
        let cover = fetchCover(album)
    else {
        say("no cover for the current track")
        return false
    }
    let screen = externalScreen()
    let scale = screen?.backingScaleFactor ?? 1
    let size = screen?.frame.size ?? CGSize(width: 2560, height: 1440)
    guard
        let picture = render(
            cover, width: Int(size.width * scale), height: Int(size.height * scale)),
        let destination = CGImageDestinationCreateWithURL(
            URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil)
    else { return false }
    CGImageDestinationAddImage(destination, picture, nil)
    return CGImageDestinationFinalize(destination)
}

let app = NSApplication.shared
let args = CommandLine.arguments
if args.contains("--check") {
    check()
    exit(0)
}
if let i = args.firstIndex(of: "--render"), i + 1 < args.count {
    exit(renderCurrent(to: args[i + 1]) ? 0 : 1)
}
// Looks for the video of the playing track, or of the Qobuz track id given, and keeps it.
if let i = args.firstIndex(of: "--find-video") {
    guard let id = i + 1 < args.count ? Int(args[i + 1]) : currentTrackID(), let found = track(id)
    else {
        print("no such track in Qobuz's database")
        exit(1)
    }
    let height = externalScreen().map { Int($0.frame.height * $0.backingScaleFactor) } ?? 1440
    guard let match = findVideo(for: found, height: height) else {
        print("could not ask YouTube")
        exit(1)
    }
    save(match, for: id)
    print(match.video.map { "video \($0): \(match.note)" } ?? "no video: \(match.note)")
    exit(0)
}
// Prints how the audio of a video lines up with the track's, from two audio files.
if let i = args.firstIndex(of: "--align"), i + 2 < args.count {
    guard let a = monoSamples(args[i + 1]).map(onsets),
        let b = monoSamples(args[i + 2]).map(onsets)
    else {
        print("could not read the audio")
        exit(1)
    }
    let started = Date()
    guard let alignment = align(track: a, video: b) else {
        print("too short to line up")
        exit(1)
    }
    if alignment.offsets.isEmpty { print("no part of the track found in the video") }
    print(String(format: "matched %.0f%%, mean score %.3f, %@, in %.2f s",
                 alignment.matched * 100, alignment.meanScore,
                 trusted(alignment) ? "trusted" : "not trusted",
                 Date().timeIntervalSince(started)))
    for (start, offset) in zip(alignment.starts, alignment.offsets) {
        print(String(format: "from %6.1f s of the track: video leads by %+.2f s", start, offset))
    }
    exit(0)
}
app.setActivationPolicy(.accessory)
pruneCache()
say("started")
let wall = Wall()
app.run()
