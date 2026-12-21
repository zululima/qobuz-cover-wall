import AVFoundation
import Accelerate
import Foundation
import SQLite3
import VideoToolbox

let videoDir = cacheDir + "/videos"
let matchDir = cacheDir + "/matches"
let workDir = cacheDir + "/work"
let keptVideoBytes: Int64 = 3_000_000_000
// A track with no official video is searched for again after this long.
let recheckAfter: TimeInterval = 30 * 86400
let logDir = qobuzDir + "/logs"
// A LaunchAgent's PATH has no Homebrew, and yt-dlp runs deno from PATH for YouTube's challenges.
let toolDirs = ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin",
                "/usr/bin", "/bin"]
let ytdlp = toolDirs.map { $0 + "/yt-dlp" }.first {
    FileManager.default.isExecutableFile(atPath: $0)
}

struct Track {
    let id: Int
    let title: String
    let version: String
    let artists: [String]
    let duration: Double
    let isrc: String
}

func firstRow(_ sql: String, _ id: Int, columns: Int32) -> [String]? {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open_v2(databaseFile, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        return nil
    }
    sqlite3_busy_timeout(db, 500)
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
    sqlite3_bind_int64(statement, 1, Int64(id))
    guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
    return (0..<columns).map { column in
        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
    }
}

func track(_ id: Int) -> Track? {
    for sql in [
        """
        SELECT json_extract(data, '$.title'), json_extract(data, '$.version'),
          json_extract(data, '$.performer.name'), json_extract(data, '$.album.artist.name'),
          json_extract(data, '$.duration'), json_extract(data, '$.isrc')
        FROM L_Track WHERE track_id = ?1
        """,
        """
        SELECT item_name, item_version, trim(artists_names), NULL, duration, NULL
        FROM Collection_Item WHERE item_type = 'track' AND item_id = ?1
        """,
    ] {
        guard let row = firstRow(sql, id, columns: 6), !row[0].isEmpty else { continue }
        var artists = [String]()
        for name in [row[2], row[3]] where !name.isEmpty && name != "Unknown" {
            if !artists.contains(name) { artists.append(name) }
        }
        return Track(id: id, title: row[0], version: row[1], artists: artists,
                     duration: Double(row[4]) ?? 0, isrc: row[5])
    }
    return nil
}

// MARK: Qobuz's clock

struct PositionSample {
    let seconds: Double
    let at: Date
}

// Qobuz writes the position about every 10 seconds while it plays, and when the track changes.
func positionSample() -> PositionSample? {
    guard let data = FileManager.default.contents(atPath: playerFile),
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let position = ((root["player"] as? [String: Any])?["data"] as? [String: Any])?[
            "position"] as? [String: Any],
        let value = position["value"] as? Double, let stamp = position["timestamp"] as? Double
    else { return nil }
    return PositionSample(seconds: value / 1000, at: Date(timeIntervalSince1970: stamp / 1000))
}

let logStamp: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

// Qobuz logs "Status has changed to Playing" and "... to Stopped" when playback starts and
// pauses, but not when it moves on to the next track.
func statusChanges() -> [(at: Date, playing: Bool)] {
    let files = (try? FileManager.default.contentsOfDirectory(
        at: URL(fileURLWithPath: logDir), includingPropertiesForKeys: [.contentModificationDateKey]))
        ?? []
    func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate ?? .distantPast
    }
    guard let log = files.filter({ $0.lastPathComponent.hasPrefix("rapport_qobuz") })
        .max(by: { modified($0) < modified($1) }),
        let handle = try? FileHandle(forReadingFrom: log)
    else { return [] }
    defer { try? handle.close() }
    let end = (try? handle.seekToEnd()) ?? 0
    try? handle.seek(toOffset: end > 65_536 ? end - 65_536 : 0)
    let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
    var changes = [(at: Date, playing: Bool)]()
    for line in text.split(separator: "\n") {
        guard let range = line.range(of: ": Status has changed to "),
            let at = logStamp.date(from: String(line[..<range.lowerBound]))
        else { continue }
        let status = line[range.upperBound...].prefix { $0.isLetter }
        changes.append((at, status == "Playing" || status == "Buffering"))
    }
    return changes
}

// Where Qobuz is in the track now: the last position it wrote, moved on by the time it has
// played since, by the play and pause times in its log.
func qobuzClock(_ sample: PositionSample, _ changes: [(at: Date, playing: Bool)], now: Date = Date())
    -> (seconds: Double, playing: Bool)
{
    var playing = changes.last(where: { $0.at <= sample.at })?.playing
        ?? (now.timeIntervalSince(sample.at) < 15)
    var seconds = sample.seconds
    var cursor = sample.at
    for change in changes where change.at > sample.at {
        if playing { seconds += change.at.timeIntervalSince(cursor) }
        cursor = change.at
        playing = change.playing
    }
    // A sample older than two of Qobuz's writes means it stopped without logging it.
    if playing, cursor == sample.at, now.timeIntervalSince(sample.at) > 25 { playing = false }
    if playing { seconds += now.timeIntervalSince(cursor) }
    return (seconds, playing)
}

// MARK: yt-dlp

final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func add(_ more: Data) { lock.lock(); data.append(more); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

func ytdlpRun(_ args: [String], timeout: TimeInterval) -> Data? {
    guard let ytdlp else { return nil }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: ytdlp)
    process.arguments = ["--no-warnings", "--no-progress", "--no-playlist"] + args
    var environment = ProcessInfo.processInfo.environment
    environment["PATH"] = toolDirs.joined(separator: ":")
    process.environment = environment
    let output = Pipe(), errors = Pipe(), collected = Collected()
    process.standardOutput = output
    process.standardError = errors
    errors.fileHandleForReading.readabilityHandler = { collected.add($0.availableData) }
    do { try process.run() } catch {
        say("could not run yt-dlp: \(error.localizedDescription)")
        return nil
    }
    let stop = DispatchWorkItem { process.terminate() }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    stop.cancel()
    errors.fileHandleForReading.readabilityHandler = nil
    guard process.terminationStatus == 0 else {
        let last = collected.text.split(separator: "\n").last.map(String.init) ?? "no message"
        say("yt-dlp \(args.last ?? "") failed: \(last)")
        return nil
    }
    return data
}

func youtubeSearch(_ query: String, count: Int) -> [[String: Any]]? {
    guard let data = ytdlpRun(["--flat-playlist", "-J", "ytsearch\(count):\(query)"], timeout: 60),
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    return root["entries"] as? [[String: Any]] ?? []
}

// YouTube refuses a download now and then with a 403 that the next try gets past.
func youtubeDownload(_ id: String, format: String, to base: String) -> String? {
    for attempt in 0..<2 {
        if attempt > 0 { Thread.sleep(forTimeInterval: 5) }
        if let data = ytdlpRun(
            ["-f", format, "-o", base + ".%(ext)s", "--print", "after_move:filepath", "--", id],
            timeout: 900),
            let path = String(decoding: data, as: UTF8.self).split(separator: "\n").last
                .map(String.init),
            FileManager.default.fileExists(atPath: path)
        {
            return path
        }
    }
    return nil
}

// MARK: Picking the official video

struct Candidate {
    let id: String
    let title: String
    let channel: String
    let duration: Double
}

let minorVersionWords: Set<String> = [
    "remaster", "remastered", "version", "edit", "radio", "single", "album", "feat", "ft",
    "featuring", "explicit", "clean", "original", "mono", "stereo", "deluxe", "bonus", "mix",
]
let notMusicVideoWords: Set<String> = [
    "lyric", "lyrics", "audio", "visualizer", "visualiser", "live", "karaoke", "reaction", "cover",
    "teaser", "trailer", "instrumental", "slowed", "reverb", "sped", "8d", "nightcore", "remix",
    "acoustic", "behind", "making", "tutorial", "amv", "fanmade", "loop", "hour",
]

// The title without what is in brackets, such as a featured artist.
func coreTitle(_ title: String) -> [String] {
    words(title.replacingOccurrences(of: "\\s*[\\(\\[].*?[\\)\\]]", with: "",
                                     options: .regularExpression))
}

// An upload that calls itself an official video, on the artist's own channel, a VEVO channel or
// another channel YouTube has verified, with the track's title and artist and no sign of a lyric
// video, a live take or a version the track is not.
func officialVideos(_ entries: [[String: Any]], for track: Track) -> [Candidate] {
    let own = Set(words(track.title + " " + track.version))
    let needed = coreTitle(track.title)
        + words(track.version).filter { !minorVersionWords.contains($0) && Int($0) == nil }
    var scored = [(Candidate, Int)]()
    for (rank, entry) in entries.enumerated() {
        guard let id = entry["id"] as? String, let title = entry["title"] as? String,
            let duration = entry["duration"] as? Double
        else { continue }
        let channel = entry["channel"] as? String ?? entry["uploader"] as? String ?? ""
        let titleWords = words(title)
        let joinedTitle = titleWords.joined(), joinedChannel = words(channel).joined()
        guard !needed.isEmpty, needed.allSatisfy(titleWords.contains) else { continue }
        let artists = track.artists.map { words($0).joined() }.filter { !$0.isEmpty }
        let ownChannel = artists.contains { joinedChannel.contains($0) }
        guard ownChannel || artists.contains(where: joinedTitle.contains) else { continue }
        let vevo = joinedChannel.hasSuffix("vevo")
        let verified = entry["channel_is_verified"] as? Bool == true
        guard ownChannel || vevo || verified else { continue }
        let official = titleWords.contains("official")
            && (titleWords.contains("video") || titleWords.contains("mv"))
        guard official || vevo else { continue }
        guard !titleWords.contains(where: { notMusicVideoWords.contains($0) && !own.contains($0) })
        else { continue }
        guard track.duration == 0
            || (duration >= track.duration * 0.5 && duration <= track.duration + 600)
        else { continue }
        var points = 10 - rank
        if ownChannel { points += 20 }
        if vevo { points += 10 }
        if verified { points += 10 }
        scored.append((Candidate(id: id, title: title, channel: channel, duration: duration), points))
    }
    return scored.sorted { $0.1 > $1.1 }.map(\.0)
}

// The track as on the album, found on YouTube by its ISRC, where it is usually the first hit.
func albumAudio(_ track: Track) -> Candidate?? {
    let query = track.isrc.isEmpty
        ? "\(track.artists.first ?? "") \(track.title) \(track.version) audio" : track.isrc
    guard let entries = youtubeSearch(query, count: 5) else { return .none }
    let needed = coreTitle(track.title)
    for entry in entries {
        guard let id = entry["id"] as? String, let title = entry["title"] as? String,
            let duration = entry["duration"] as? Double
        else { continue }
        let titleWords = words(title)
        guard needed.allSatisfy(titleWords.contains),
            track.duration == 0 || abs(duration - track.duration) <= 12,
            !titleWords.contains("live") || words(track.version).contains("live")
        else { continue }
        return .some(Candidate(id: id, title: title,
                               channel: entry["channel"] as? String ?? "", duration: duration))
    }
    return .some(nil)
}

// MARK: Alignment

let featureRate = 8000
let fftSize = 512
// 10 ms between frames.
let hop = 80
let framesPerSecond = Double(featureRate) / Double(hop)

// Mono at featureRate, from the m4a audio yt-dlp downloads.
func monoSamples(_ path: String) -> [Float]? {
    guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
        let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: Double(featureRate), channels: 1,
            interleaved: false),
        let converter = AVAudioConverter(from: file.processingFormat, to: target)
    else { return nil }
    let chunk: AVAudioFrameCount = 65_536
    let ratio = target.sampleRate / file.processingFormat.sampleRate
    guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk),
        let output = AVAudioPCMBuffer(
            pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(chunk) * ratio) + 1024)
    else { return nil }
    var samples = [Float](), finished = false, unreadable = false
    while true {
        output.frameLength = 0
        var failure: NSError?
        let status = converter.convert(to: output, error: &failure) { _, state in
            if !finished, file.framePosition < file.length {
                do { try file.read(into: input, frameCount: chunk) } catch { unreadable = true }
                if !unreadable, input.frameLength > 0 {
                    state.pointee = .haveData
                    return input
                }
            }
            finished = true
            state.pointee = .endOfStream
            return nil
        }
        if status == .error || unreadable { return nil }
        samples += UnsafeBufferPointer(start: output.floatChannelData![0],
                                       count: Int(output.frameLength))
        if status == .endOfStream { return samples }
    }
}

// How much new sound starts in each frame, as the rise in log magnitude from 60 Hz to 4 kHz. It
// survives a different mix or level, such as a video's added sound or a louder master.
func onsets(_ samples: [Float]) -> [Float] {
    let half = fftSize / 2
    let log2n = vDSP_Length(log2(Double(fftSize)))
    guard samples.count >= fftSize,
        let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
    else { return [] }
    defer { vDSP_destroy_fftsetup(setup) }
    var window = [Float](repeating: 0, count: fftSize)
    vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
    let count = (samples.count - fftSize) / hop + 1
    var flux = [Float](repeating: 0, count: count)
    var frame = [Float](repeating: 0, count: fftSize)
    var real = [Float](repeating: 0, count: half), imag = [Float](repeating: 0, count: half)
    var magnitudes = [Float](repeating: 0, count: half)
    var previous = [Float](repeating: 0, count: half)
    samples.withUnsafeBufferPointer { all in
        for f in 0..<count {
            vDSP_vmul(all.baseAddress! + f * hop, 1, window, 1, &frame, 1, vDSP_Length(fftSize))
            real.withUnsafeMutableBufferPointer { r in
                imag.withUnsafeMutableBufferPointer { i in
                    var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                    frame.withUnsafeBufferPointer {
                        $0.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    vDSP_zvabs(&split, 1, &magnitudes, 1, vDSP_Length(half))
                }
            }
            var rise: Float = 0
            for bin in 4..<half {
                let level = log1pf(magnitudes[bin] * 10)
                rise += max(0, level - previous[bin])
                previous[bin] = level
            }
            flux[f] = rise
        }
    }
    // Take away the local average, so loud and quiet passages weigh the same.
    let reach = 25
    var sums = [Double](repeating: 0, count: count + 1)
    for i in 0..<count { sums[i + 1] = sums[i] + Double(flux[i]) }
    return (0..<count).map { i in
        let a = max(0, i - reach), b = min(count, i + reach + 1)
        return flux[i] - Float((sums[b] - sums[a]) / Double(b - a))
    }
}

struct Peak {
    let lag: Int
    let score: Float
}

// The best few lags of the track's frames from `start` within the video, each scored by Pearson
// correlation, at least a second apart.
func peaks(_ track: [Float], start: Int, length: Int, video: [Float], sums: [Double],
           squares: [Double], keep: Int = 4) -> [Peak]
{
    let lags = video.count - length + 1
    guard lags > 0 else { return [] }
    var piece = Array(track[start..<(start + length)])
    var mean: Float = 0
    vDSP_meanv(piece, 1, &mean, vDSP_Length(length))
    var negative = -mean
    vDSP_vsadd(piece, 1, &negative, &piece, 1, vDSP_Length(length))
    var energy: Float = 0
    vDSP_svesq(piece, 1, &energy, vDSP_Length(length))
    guard energy > 1e-6 else { return [] }
    var raw = [Float](repeating: 0, count: lags)
    vDSP_conv(video, 1, piece, 1, &raw, 1, vDSP_Length(lags), vDSP_Length(length))
    let n = Double(length), norm = Double(energy).squareRoot()
    var scores = [Float](repeating: 0, count: lags)
    for lag in 0..<lags {
        let s = sums[lag + length] - sums[lag], s2 = squares[lag + length] - squares[lag]
        let spread = max(s2 - s * s / n, 1e-9).squareRoot()
        scores[lag] = Float(Double(raw[lag]) / (norm * spread))
    }
    var found = [Peak]()
    for _ in 0..<keep {
        var best: Float = 0
        var at: vDSP_Length = 0
        vDSP_maxvi(scores, 1, &best, &at, vDSP_Length(lags))
        guard best > 0 else { break }
        found.append(Peak(lag: Int(at), score: best))
        let a = max(0, Int(at) - Int(framesPerSecond)), b = min(lags, Int(at) + Int(framesPerSecond))
        for i in a..<b { scores[i] = -1 }
    }
    return found
}

struct Alignment {
    // Track second where each part starts, and the video's lead over the track from there.
    var starts: [Double]
    var offsets: [Double]
    var matched: Double
    var meanScore: Double

    func offset(at seconds: Double) -> Double {
        guard var i = starts.indices.first else { return 0 }
        while i + 1 < starts.count, starts[i + 1] <= seconds { i += 1 }
        return offsets[i]
    }
}

let windowFrames = 1500
let stepFrames = 500
// A window whose best lag scores below this is left out instead of trusted.
let gapScore: Float = 0.3
// What a cut to another place in the video costs, so a repeated chorus does not make one.
let jumpCost: Float = 0.4

// Lines each 15 s window of the track up with the video, then keeps the path through the
// windows' best lags that scores highest with the fewest jumps, since a chorus matches in more
// than one place. A jump is where the video is cut differently from the track.
func align(track: [Float], video: [Float]) -> Alignment? {
    let length = min(windowFrames, track.count)
    guard length >= Int(framesPerSecond * 5), video.count >= length else { return nil }
    var sums = [Double](repeating: 0, count: video.count + 1)
    var squares = sums
    for (i, v) in video.enumerated() {
        sums[i + 1] = sums[i] + Double(v)
        squares[i + 1] = squares[i] + Double(v) * Double(v)
    }
    var starts = Array(stride(from: 0, through: track.count - length, by: stepFrames))
    if let last = starts.last, last < track.count - length { starts.append(track.count - length) }
    let options: [[Peak]] = starts.map {
        peaks(track, start: $0, length: length, video: video, sums: sums, squares: squares)
            .filter { $0.score >= gapScore }
    }
    let heard = options.filter { !$0.isEmpty }.count
    // Viterbi over each window's peaks plus a gap; a gap joins anything at no cost.
    var value = [[Float]](), back = [[Int]]()
    for (w, peaks) in options.enumerated() {
        var row = [Float](), from = [Int]()
        for choice in 0...peaks.count {
            let gain = choice < peaks.count ? peaks[choice].score : gapScore * 0.9
            guard w > 0 else {
                row.append(gain)
                from.append(-1)
                continue
            }
            var best = -Float.infinity, bestFrom = 0
            for (p, previous) in value[w - 1].enumerated() {
                var cost: Float = 0
                if choice < peaks.count, p < options[w - 1].count {
                    let before = options[w - 1][p].lag - starts[w - 1]
                    let now = peaks[choice].lag - starts[w]
                    if abs(before - now) > Int(framesPerSecond / 10) { cost = jumpCost }
                }
                if previous - cost > best {
                    best = previous - cost
                    bestFrom = p
                }
            }
            row.append(best + gain)
            from.append(bestFrom)
        }
        value.append(row)
        back.append(from)
    }
    guard let lastRow = value.last else { return nil }
    var choice = lastRow.indices.max { lastRow[$0] < lastRow[$1] }!
    var path = [Int](repeating: 0, count: options.count)
    for w in stride(from: options.count - 1, through: 0, by: -1) {
        path[w] = choice
        choice = back[w][choice]
    }
    // Neighbouring windows with the same lead become one part.
    var result = Alignment(starts: [0], offsets: [], matched: 0, meanScore: 0)
    var spans = [(first: Int, last: Int)]()
    var total: Float = 0, used = 0
    var weighted = 0.0, weight = 0.0
    for (w, choice) in path.enumerated() where choice < options[w].count {
        let peak = options[w][choice]
        let offset = Double(peak.lag - starts[w]) / framesPerSecond
        total += peak.score
        used += 1
        if let current = result.offsets.last, abs(current - offset) <= 0.1 {
            weighted += offset * Double(peak.score)
            weight += Double(peak.score)
            result.offsets[result.offsets.count - 1] = weighted / weight
            spans[spans.count - 1].last = starts[w]
        } else {
            result.offsets.append(offset)
            spans.append((starts[w], starts[w]))
            weighted = offset * Double(peak.score)
            weight = Double(peak.score)
        }
    }
    guard used > 0 else { return Alignment(starts: [], offsets: [], matched: 0, meanScore: 0) }
    // A part only one window long is a chorus heard elsewhere, which would flash a jump.
    while result.offsets.count > 1, let k = spans.indices.first(where: { spans[$0].first == spans[$0].last }) {
        result.offsets.remove(at: k)
        spans.remove(at: k)
        if k > 0, k < spans.count, abs(result.offsets[k - 1] - result.offsets[k]) <= 0.1 {
            spans[k - 1].last = spans[k].last
            result.offsets.remove(at: k)
            spans.remove(at: k)
        }
    }
    // Each cut is put where the frames before it match the last part's lead best and the frames
    // after it the next part's, between the windows on either side of it.
    for k in 1..<result.offsets.count {
        let a = Int((result.offsets[k - 1] * framesPerSecond).rounded())
        let b = Int((result.offsets[k] * framesPerSecond).rounded())
        let from = spans[k - 1].last, to = min(track.count, spans[k].first + length)
        func product(_ t: Int, _ lag: Int) -> Float {
            video.indices.contains(t + lag) ? track[t] * video[t + lag] : 0
        }
        var before: Float = 0, after: Float = 0
        for t in from..<to { after += product(t, b) }
        var best = before + after, cut = from
        for t in from..<to {
            before += product(t, a)
            after -= product(t, b)
            if before + after > best {
                best = before + after
                cut = t + 1
            }
        }
        result.starts.append(Double(cut) / framesPerSecond)
    }
    result.matched = Double(used) / Double(max(heard, 1))
    result.meanScore = Double(total) / Double(used)
    return result
}

// Most of the track found in the video, at scores a different song does not reach.
func trusted(_ alignment: Alignment) -> Bool {
    alignment.matched >= 0.6 && alignment.meanScore >= 0.45
        && alignment.offsets.count <= 6
}

// MARK: Matches on disk

struct Match: Codable {
    var video: String?
    var title: String?
    var channel: String?
    var starts: [Double]
    var offsets: [Double]
    var checked: Date
    var note: String

    var alignment: Alignment {
        Alignment(starts: starts, offsets: offsets, matched: 1, meanScore: 1)
    }
}

func matchFile(_ track: Int) -> String { matchDir + "/\(track).json" }
func videoFile(_ id: String) -> String { videoDir + "/\(id).mp4" }

func savedMatch(_ track: Int) -> Match? {
    guard let data = FileManager.default.contents(atPath: matchFile(track)),
        let match = try? JSONDecoder().decode(Match.self, from: data)
    else { return nil }
    if let video = match.video {
        return FileManager.default.fileExists(atPath: videoFile(video)) ? match : nil
    }
    return Date().timeIntervalSince(match.checked) < recheckAfter ? match : nil
}

func save(_ match: Match, for track: Int) {
    try? FileManager.default.createDirectory(atPath: matchDir, withIntermediateDirectories: true)
    if let data = try? JSONEncoder().encode(match) {
        FileManager.default.createFile(atPath: matchFile(track), contents: data)
    }
}

func pruneVideos(keeping current: String?) {
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: videoDir) else { return }
    var files = names.map { videoDir + "/" + $0 }.map { path -> (String, Date, Int64) in
        let attributes = try? fm.attributesOfItem(atPath: path)
        return (path, attributes?[.modificationDate] as? Date ?? .distantPast,
                (attributes?[.size] as? NSNumber)?.int64Value ?? 0)
    }
    files.sort { $0.1 > $1.1 }
    var total: Int64 = 0
    for (path, _, size) in files {
        total += size
        if total > keptVideoBytes, path != current.map(videoFile) { try? fm.removeItem(atPath: path) }
    }
}

// The video format: AV1 where the Mac decodes it in hardware, which YouTube has at more sizes
// and fewer bytes, else H.264, at most the display's height and without sound, since Qobuz plays it.
func videoFormat(height: Int) -> String {
    let h = "[height<=\(height)][ext=mp4]"
    var choices = ["bv[vcodec^=avc1]\(h)", "bv\(h)", "bv[ext=mp4]"]
    if VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) {
        choices.insert("bv[vcodec^=av01][dynamic_range=SDR]\(h)", at: 0)
    }
    return choices.joined(separator: "/")
}

let audioFormat = "139/140/ba[ext=m4a]"

// nil when YouTube could not be asked, so the next play tries again.
func findVideo(for track: Track, height: Int) -> Match? {
    func none(_ note: String) -> Match {
        say("track \(track.id): \(note)")
        return Match(video: nil, title: nil, channel: nil, starts: [], offsets: [],
                     checked: Date(), note: note)
    }
    guard ytdlp != nil else { return none("no yt-dlp in \(toolDirs.joined(separator: ", "))") }
    let artist = track.artists.first ?? ""
    guard let results = youtubeSearch(
        "\(artist) \(track.title) \(track.version) official music video", count: 10)
    else { return nil }
    let candidates = officialVideos(results, for: track)
    guard !candidates.isEmpty else { return none("no official video") }
    guard let found = albumAudio(track) else { return nil }
    guard let reference = found else { return none("no album audio on YouTube to sync to") }
    let fm = FileManager.default
    try? fm.removeItem(atPath: workDir)
    try? fm.createDirectory(atPath: workDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(atPath: workDir) }
    guard let referencePath = youtubeDownload(reference.id, format: audioFormat,
                                              to: workDir + "/track"),
        let trackOnsets = monoSamples(referencePath).map(onsets)
    else { return nil }
    for candidate in candidates.prefix(2) {
        guard let path = youtubeDownload(candidate.id, format: audioFormat,
                                         to: workDir + "/" + candidate.id),
            let videoOnsets = monoSamples(path).map(onsets)
        else { return nil }
        guard let alignment = align(track: trackOnsets, video: videoOnsets) else { continue }
        let summary = String(
            format: "%.0f%% matched at %.2f, %d part(s)", alignment.matched * 100,
            alignment.meanScore, alignment.offsets.count)
        guard trusted(alignment) else {
            say("track \(track.id): \(candidate.id) \"\(candidate.title)\" does not line up: \(summary)")
            continue
        }
        try? fm.createDirectory(atPath: videoDir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: videoFile(candidate.id)) {
            guard let downloaded = youtubeDownload(
                candidate.id, format: videoFormat(height: height), to: workDir + "/video")
            else { return nil }
            try? fm.moveItem(atPath: downloaded, toPath: videoFile(candidate.id))
        }
        pruneVideos(keeping: candidate.id)
        let leads = alignment.offsets.map { String(format: "%+.2f s", $0) }.joined(separator: ", ")
        say("track \(track.id): video \(candidate.id) \"\(candidate.title)\", \(summary), video leads by \(leads)")
        return Match(video: candidate.id, title: candidate.title, channel: candidate.channel,
                     starts: alignment.starts, offsets: alignment.offsets, checked: Date(),
                     note: summary)
    }
    return none("official video found, but its sound does not line up with the track")
}
