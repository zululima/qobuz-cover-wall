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
let coverShare: CGFloat = 0.8
let fadeDuration: CFTimeInterval = 0.8
// Qobuz's full-screen player fades from a muted shade of the cover's main colour at the top to
// this grey at the bottom, in a straight line. For WannaCry it showed #6588aa: hue 210, saturation
// 0.30, lightness 0.53.
let topSaturation: Float = 0.3
let topLightness: ClosedRange<Float> = 0.25...0.53
let bottomGrey: Float = 0x18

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
func currentTrackID() -> Int? {
    guard let data = FileManager.default.contents(atPath: playerFile),
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let queue = (root["playqueue"] as? [String: Any])?["data"] as? [String: Any],
        let index = queue["currentIndex"] as? Int
    else { return nil }
    let shuffled = queue["shuffled"] as? Bool ?? false
    let items = queue[shuffled ? "shuffledItems" : "items"] as? [[String: Any]] ?? []
    guard items.indices.contains(index) else { return nil }
    return items[index]["trackId"] as? Int
}

// Qobuz caches each track it plays in L_Track and keeps favourite tracks in Collection_Item.
func albumID(of track: Int) -> String? {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open_v2(databaseFile, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        return nil
    }
    sqlite3_busy_timeout(db, 500)
    for sql in [
        "SELECT album_id FROM L_Track WHERE track_id = ?1",
        "SELECT release_id FROM Collection_Item WHERE item_type = 'track' AND item_id = ?1",
    ] {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { continue }
        sqlite3_bind_int64(statement, 1, Int64(track))
        if sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) {
            let id = String(cString: text)
            if !id.isEmpty { return id }
        }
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

func download(_ url: URL) -> Data? {
    var result: Data?
    let done = DispatchSemaphore(value: 0)
    var request = URLRequest(url: url)
    request.timeoutInterval = 15
    URLSession(configuration: .ephemeral).dataTask(with: request) { data, response, error in
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 200 {
            result = data
        } else {
            say("could not download \(url): \(error?.localizedDescription ?? "status \(status)")")
        }
        done.signal()
    }.resume()
    done.wait()
    return result
}

// Blocks, so the wall calls it off the main thread.
func fetchCover(_ album: String) -> CGImage? {
    let cached = cacheDir + "/\(album).jpg"
    if let cover = image(atPath: cached) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: cached)
        return cover
    }
    if let url = coverURL(album), let data = download(url), let cover = image(from: data) {
        try? FileManager.default.createDirectory(
            atPath: cacheDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: cached, contents: data)
        return cover
    }
    return image(atPath: qobuzDir + "/tmp/Assets/\(album)/large_cover.png")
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
    let path = CGPath(roundedRect: rect, cornerWidth: side * 0.008, cornerHeight: side * 0.008,
                      transform: nil)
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
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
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
        guard qobuzRunning() else {
            playerStamp = nil
            return hide("hidden: Qobuz is not running")
        }
        let stamp = (try? FileManager.default.attributesOfItem(atPath: playerFile))?[
            .modificationDate] as? Date
        if stamp != playerStamp {
            playerStamp = stamp
            wantedTrack = currentTrackID()
        }
        guard let wanted = wantedTrack else { return hide("hidden: Qobuz has no track") }
        if wanted == shownTrack {
            if !window.isVisible { redraw(fade: false) }
            return
        }
        guard loadingTrack == nil, Date() >= nextTry else { return }
        guard let album = albumID(of: wanted) else {
            nextTry = Date().addingTimeInterval(2)
            return note("track \(wanted) has no album in Qobuz's database yet")
        }
        if album == shownAlbum, cover != nil {
            shownTrack = wanted
            if !window.isVisible { redraw(fade: false) }
            return note("track \(wanted), album \(album)")
        }
        loadingTrack = wanted
        DispatchQueue.global(qos: .utility).async {
            let image = fetchCover(album)
            DispatchQueue.main.async { self.loaded(image, track: wanted, album: album) }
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
        window.orderFront(nil)
    }
}

func check() {
    print("Qobuz running: \(qobuzRunning() ? "yes" : "no")")
    guard let track = currentTrackID() else { return print("Track: none in \(playerFile)") }
    print("Track: \(track)")
    guard let album = albumID(of: track) else {
        return print("Album: not in Qobuz's database")
    }
    print("Album: \(album)")
    print("Cover: \(coverURL(album)?.absoluteString ?? "no address")")
    let cached = FileManager.default.fileExists(atPath: cacheDir + "/\(album).jpg")
    print("Cached: \(cached ? "yes" : "no")")
    if let screen = externalScreen() {
        print("Display: \(screen.localizedName), \(Int(screen.frame.width)) x "
              + "\(Int(screen.frame.height)) points at scale \(Int(screen.backingScaleFactor))")
    } else {
        print("Display: no external display")
    }
}

func renderCurrent(to path: String) -> Bool {
    guard let track = currentTrackID(), let album = albumID(of: track),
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
app.setActivationPolicy(.accessory)
pruneCache()
say("started")
let wall = Wall()
app.run()
