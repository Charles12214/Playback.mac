import Foundation
import CryptoKit

struct LyricsFetchResult: Sendable {
    let lines: [LyricLine]
    let isWordSynced: Bool
    let sourceLabel: String
}

/// User-supplied `.lrc` / `.ttml` overrides, stored in ~/Library/Application Support/Playback/Lyrics.
enum LyricsStore {
    private static var dir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Playback/Lyrics", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private static func hashKey(for t: TrackInfo) -> String {
        let raw = "\(Normalize.key(t.artist))|\(Normalize.key(t.title))"
        return SHA256.hash(data: Data(raw.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
    }

    private static func lrcFile(for t: TrackInfo) -> URL {
        dir.appendingPathComponent("\(hashKey(for: t)).lrc")
    }

    private static func ttmlFile(for t: TrackInfo) -> URL {
        dir.appendingPathComponent("\(hashKey(for: t)).ttml")
    }

    static func load(for t: TrackInfo) -> String? {
        if let ttml = try? String(contentsOf: ttmlFile(for: t), encoding: .utf8) { return ttml }
        return try? String(contentsOf: lrcFile(for: t), encoding: .utf8)
    }

    static func save(_ text: String, for t: TrackInfo) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("<tt") || trimmed.contains("begin=") {
            try? FileManager.default.removeItem(at: lrcFile(for: t))
            try? text.write(to: ttmlFile(for: t), atomically: true, encoding: .utf8)
        } else {
            try? FileManager.default.removeItem(at: ttmlFile(for: t))
            try? text.write(to: lrcFile(for: t), atomically: true, encoding: .utf8)
        }
    }

    static func remove(for t: TrackInfo) {
        try? FileManager.default.removeItem(at: lrcFile(for: t))
        try? FileManager.default.removeItem(at: ttmlFile(for: t))
    }

    static func exists(for t: TrackInfo) -> Bool {
        FileManager.default.fileExists(atPath: ttmlFile(for: t).path)
            || FileManager.default.fileExists(atPath: lrcFile(for: t).path)
    }
}

enum Normalize {
    /// Lowercase, drop bracketed parts ("(feat. X)", "[Remastered]") and punctuation.
    static func key(_ s: String) -> String {
        var t = s.lowercased()
        t = t.replacingOccurrences(of: #"[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s-\s.*(remaster|version|edit|mix|live).*$"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"[^\p{L}\p{N}\s]"#, with: "", options: .regularExpression)
        return t.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// Multi-tier lyrics resolution:
/// User override → LyricsPlus v2 (true word-by-word syllable sync) → LRCLIB + VocalCadenceEngine.
actor LyricsService {
    static let shared = LyricsService()
    private var cache: [String: LyricsFetchResult] = [:]

    func lyrics(for t: TrackInfo, useCache: Bool = true) async -> LyricsFetchResult {
        if let custom = LyricsStore.load(for: t) {
            let parsed = LRCParser.parseAuto(custom)
            if !parsed.lines.isEmpty {
                return LyricsFetchResult(
                    lines: parsed.lines,
                    isWordSynced: parsed.isWordSynced,
                    sourceLabel: parsed.isWordSynced ? "Custom (Word-by-Word)" : "Custom"
                )
            }
        }

        let key = "\(Normalize.key(t.artist))|\(Normalize.key(t.title))|\(Int(t.duration))"
        if useCache, let hit = cache[key] { return hit }

        // Tier 1: Word-by-word synced lyrics via LyricsPlus v2
        if let wp = await fetchWordSyncedLyrics(for: t), !wp.lines.isEmpty {
            cache[key] = wp
            return wp
        }

        // Tier 2: Standard synced LRC via LRCLIB enhanced with VocalCadenceEngine
        var lrc = await exact(t)
        if lrc == nil { lrc = await bestSearchResult(t) }
        if let lrc {
            let parsed = LRCParser.parseAuto(lrc)
            let result = LyricsFetchResult(
                lines: parsed.lines,
                isWordSynced: parsed.isWordSynced,
                sourceLabel: parsed.isWordSynced ? "Word-by-Word" : "Adaptive Flow"
            )
            if !result.lines.isEmpty { cache[key] = result }
            return result
        }

        return LyricsFetchResult(lines: [], isWordSynced: false, sourceLabel: "")
    }

    // MARK: - LyricsPlus v2 Word-by-Word Provider

    private func fetchWordSyncedLyrics(for t: TrackInfo) async -> LyricsFetchResult? {
        guard var c = URLComponents(string: "https://lyricsplus.binimum.org/v2/lyrics/get") else { return nil }
        var items: [URLQueryItem] = [
            URLQueryItem(name: "title", value: t.title),
            URLQueryItem(name: "artist", value: t.artist)
        ]
        if !t.album.isEmpty {
            items.append(URLQueryItem(name: "album", value: t.album))
        }
        if t.duration > 1 {
            items.append(URLQueryItem(name: "duration", value: String(Int(t.duration.rounded()))))
        }
        c.queryItems = items
        guard let url = c.url else { return nil }

        var req = URLRequest(url: url)
        req.setValue("Playback.mac/1.1 (https://github.com/Charles12214)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 4.5

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawLines = json["lyrics"] as? [[String: Any]], !rawLines.isEmpty else {
            return nil
        }

        var built: [LyricLine] = []
        built.reserveCapacity(rawLines.count)

        for (lineIdx, item) in rawLines.enumerated() {
            let timeMs = (item["time"] as? NSNumber)?.doubleValue ?? 0
            let durMs = (item["duration"] as? NSNumber)?.doubleValue ?? 0
            let start = max(0, timeMs / 1000.0)
            let lineEnd = start + max(0.3, durMs / 1000.0)
            let lineText = (item["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            var syllables: [LyricSyllable] = []
            if let rawSyls = item["syllabus"] as? [[String: Any]], !rawSyls.isEmpty {
                for (sIdx, sItem) in rawSyls.enumerated() {
                    let sTimeMs = (sItem["time"] as? NSNumber)?.doubleValue ?? timeMs
                    let sDurMs = (sItem["duration"] as? NSNumber)?.doubleValue ?? 200
                    let sText = sItem["text"] as? String ?? ""
                    guard !sText.isEmpty else { continue }
                    let sStart = max(0, sTimeMs / 1000.0)
                    let sEnd = max(sStart + 0.05, sStart + max(0.05, sDurMs / 1000.0))
                    let element = sItem["element"] as? [String: Any]
                    let isBG = (sItem["isBackground"] as? Bool ?? false)
                        || (element?["isBackground"] as? Bool ?? false)
                        || ((element?["role"] as? String) == "x-bg")
                    syllables.append(LyricSyllable(
                        id: sIdx,
                        start: sStart,
                        end: sEnd,
                        text: sText,
                        isBackground: isBG
                    ))
                }
            }

            let sortedSyls = syllables.sorted { $0.start < $1.start }
            let resolvedText = lineText.isEmpty ? sortedSyls.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines) : lineText
            guard !resolvedText.isEmpty else { continue }

            // Guard against corrupt timestamps on single-syllable stubs
            let hasValidWordTiming = !sortedSyls.isEmpty && (sortedSyls.last!.end > sortedSyls.first!.start)
            built.append(LyricLine(
                time: start,
                endTime: max(lineEnd, sortedSyls.last?.end ?? lineEnd),
                text: resolvedText,
                syllables: hasValidWordTiming ? sortedSyls : [],
                isWordSynced: hasValidWordTiming
            ))
            _ = lineIdx
        }

        let sorted = built.sorted { $0.time < $1.time }
        guard !sorted.isEmpty else { return nil }

        let wordSyncedCount = sorted.filter(\.isWordSynced).count
        let isMostlyWordSynced = wordSyncedCount > 0 && wordSyncedCount >= max(1, sorted.count / 3)
        let filled = VocalCadenceEngine.synthesizeSyllables(for: sorted)
        let withBreaks = VocalCadenceEngine.insertInstrumentalBreaks(into: filled)
        return LyricsFetchResult(
            lines: withBreaks,
            isWordSynced: isMostlyWordSynced,
            sourceLabel: isMostlyWordSynced ? "Word-by-Word" : "Adaptive Flow"
        )
    }

    // MARK: - LRCLIB Fallback Provider

    private func request(_ path: String, _ items: [URLQueryItem]) async -> Any? {
        var c = URLComponents(string: "https://lrclib.net/api/\(path)")!
        c.queryItems = items
        var req = URLRequest(url: c.url!)
        req.setValue("Playback.mac/1.1 (https://github.com/Charles12214)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 10
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    /// Exact match; only trusted if its length is within ~1.5 s of the real track.
    private func exact(_ t: TrackInfo) async -> String? {
        guard let json = await request("get", [
            .init(name: "artist_name", value: t.artist),
            .init(name: "track_name", value: t.title),
            .init(name: "album_name", value: t.album),
            .init(name: "duration", value: String(Int(t.duration.rounded())))
        ]) as? [String: Any],
              let synced = json["syncedLyrics"] as? String, !synced.isEmpty else { return nil }
        let d = json["duration"] as? Double ?? t.duration
        return t.duration > 0 && abs(d - t.duration) > 1.5 ? nil : synced
    }

    /// Scores every search hit by length, title, artist and album agreement.
    private func bestSearchResult(_ t: TrackInfo) async -> String? {
        let cleanTitle = Normalize.key(t.title)
        var hits: [[String: Any]] = []
        for items in [
            [URLQueryItem(name: "track_name", value: cleanTitle), URLQueryItem(name: "artist_name", value: t.artist)],
            [URLQueryItem(name: "q", value: "\(t.artist) \(cleanTitle)")]
        ] {
            if let arr = await request("search", items) as? [[String: Any]] { hits += arr }
        }
        let wantTitle = cleanTitle, wantArtist = Normalize.key(t.artist), wantAlbum = Normalize.key(t.album)

        func score(_ h: [String: Any]) -> Double? {
            guard let s = h["syncedLyrics"] as? String, !s.isEmpty else { return nil }
            let diff = t.duration > 0 ? abs((h["duration"] as? Double ?? 0) - t.duration) : 0
            if diff > 3 { return nil }
            var sc = diff
            if Normalize.key(h["trackName"] as? String ?? "") != wantTitle { sc += 2 }
            let a = Normalize.key(h["artistName"] as? String ?? "")
            if !(a == wantArtist || a.contains(wantArtist) || wantArtist.contains(a)) { sc += 3 }
            if Normalize.key(h["albumName"] as? String ?? "") != wantAlbum { sc += 0.5 }
            return sc
        }
        return hits.compactMap { h in score(h).map { (h, $0) } }
            .min { $0.1 < $1.1 }?.0["syncedLyrics"] as? String
    }
}
