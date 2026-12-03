import Foundation

enum MusicSource: Equatable, Hashable, Sendable {
    case appleMusic
    case spotify
    case spotifyConnect(deviceName: String, deviceType: String)
    case playbackLink(deviceName: String, appName: String)

    var isRemote: Bool {
        switch self {
        case .appleMusic, .spotify:
            return false
        case .spotifyConnect, .playbackLink:
            return true
        }
    }

    var displayName: String {
        switch self {
        case .appleMusic:
            return "Apple Music"
        case .spotify:
            return "Spotify"
        case .spotifyConnect(let deviceName, _):
            return deviceName.isEmpty ? "Spotify Connect" : "Spotify • \(deviceName)"
        case .playbackLink(let deviceName, let appName):
            if !deviceName.isEmpty && !appName.isEmpty {
                return "\(deviceName) (\(appName))"
            } else if !deviceName.isEmpty {
                return deviceName
            } else if !appName.isEmpty {
                return appName
            }
            return "Playback Link"
        }
    }

    var badgeLabel: String? {
        switch self {
        case .appleMusic, .spotify:
            return nil
        case .spotifyConnect(let deviceName, _):
            return deviceName.isEmpty ? "Spotify Connect" : deviceName
        case .playbackLink(let deviceName, let appName):
            return deviceName.isEmpty ? (appName.isEmpty ? "Remote Device" : appName) : deviceName
        }
    }

    var sfSymbol: String {
        switch self {
        case .appleMusic:
            return "music.note"
        case .spotify:
            return "dot.radiowaves.left.and.right"
        case .spotifyConnect(_, let deviceType):
            switch deviceType.lowercased() {
            case "smartphone": return "iphone"
            case "tablet": return "ipad"
            case "speaker", "avr", "stb", "audiocast": return "hifispeaker"
            case "tv": return "tv"
            default: return "dot.radiowaves.left.and.right"
            }
        case .playbackLink(let deviceName, _):
            let lower = deviceName.lowercased()
            if lower.contains("iphone") || lower.contains("ios") { return "iphone" }
            if lower.contains("ipad") { return "ipad" }
            if lower.contains("android") || lower.contains("pixel") || lower.contains("galaxy") || lower.contains("droid") {
                return "smartphone"
            }
            return "antenna.radiowaves.left.and.right"
        }
    }
}

struct TrackInfo: Equatable, Sendable {
    var title: String
    var artist: String
    var album: String
    var duration: TimeInterval   // seconds
    var source: MusicSource
    var artworkURL: URL? = nil
    var artworkData: Data? = nil

    func sameSong(as other: TrackInfo) -> Bool {
        title.caseInsensitiveCompare(other.title) == .orderedSame
            && artist.caseInsensitiveCompare(other.artist) == .orderedSame
            && album.caseInsensitiveCompare(other.album) == .orderedSame
    }
}

struct LyricSyllable: Identifiable, Equatable, Hashable, Sendable {
    let id: Int
    let start: TimeInterval
    let end: TimeInterval
    let text: String
    let isBackground: Bool
}

struct LyricLine: Identifiable, Equatable, Sendable {
    let id = UUID()
    let time: TimeInterval
    let endTime: TimeInterval
    let text: String
    let syllables: [LyricSyllable]
    let isWordSynced: Bool

    init(
        time: TimeInterval,
        endTime: TimeInterval = 0,
        text: String,
        syllables: [LyricSyllable] = [],
        isWordSynced: Bool = false
    ) {
        self.time = time
        self.endTime = endTime > time ? endTime : time
        self.text = text
        self.syllables = syllables
        self.isWordSynced = isWordSynced
    }
}

// MARK: - Vocal Cadence Engine (Adaptive Flow for Line-Synced Lyrics)

enum VocalCadenceEngine {
    private static let unstressedWords: Set<String> = [
        "a", "an", "the", "to", "of", "in", "on", "at", "by", "for", "and", "or",
        "but", "is", "are", "was", "were", "be", "my", "your", "our", "his", "her",
        "its", "it", "i", "you", "we", "me", "ya", "na", "la", "da", "oh", "ooh"
    ]

    /// Generates per-word syllable-weighted timing for lines lacking explicit word timestamps,
    /// replacing linear character caps so sustained ballads slow down and fast lines stay agile.
    static func synthesizeSyllables(for lines: [LyricLine]) -> [LyricLine] {
        guard !lines.isEmpty else { return lines }
        var result: [LyricLine] = []
        result.reserveCapacity(lines.count)

        for idx in lines.indices {
            let line = lines[idx]
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                let nextT = idx + 1 < lines.count ? lines[idx + 1].time : line.time + 4.0
                result.append(LyricLine(
                    time: line.time,
                    endTime: max(line.endTime, nextT),
                    text: "",
                    syllables: [],
                    isWordSynced: false
                ))
                continue
            }

            if !line.syllables.isEmpty {
                let lastEnd = line.syllables.map(\.end).max() ?? line.endTime
                result.append(LyricLine(
                    time: line.time,
                    endTime: max(line.endTime, lastEnd),
                    text: line.text,
                    syllables: line.syllables,
                    isWordSynced: line.isWordSynced
                ))
                continue
            }

            let rawWords = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !rawWords.isEmpty else { continue }

            let wordWeights = rawWords.enumerated().map { (wIdx, word) -> Double in
                weight(for: word, isLastWord: wIdx == rawWords.count - 1)
            }
            let totalSyllables = rawWords.reduce(0) { $0 + estimateSyllables(in: $1) }
            let nextStart = idx + 1 < lines.count ? lines[idx + 1].time : (line.time + max(3.5, Double(totalSyllables) * 0.45 + 1.2))
            let gap = max(0.35, nextStart - line.time)

            let sungDuration: TimeInterval
            if gap > 6.5 {
                sungDuration = min(gap - 0.8, max(3.0, Double(totalSyllables) * 0.55 + 1.4))
            } else {
                let slowUpper = min(gap * 0.88, Double(totalSyllables) * 0.52 + 0.9)
                let fastFloor = Double(totalSyllables) * 0.22 + 0.35
                sungDuration = min(gap * 0.94, max(slowUpper, fastFloor))
            }

            let totalWeight = max(0.1, wordWeights.reduce(0, +))
            var cursor = line.time
            var syllables: [LyricSyllable] = []
            syllables.reserveCapacity(rawWords.count)

            for (wIdx, word) in rawWords.enumerated() {
                let share = sungDuration * (wordWeights[wIdx] / totalWeight)
                let end = cursor + max(0.08, share)
                let display = wIdx < rawWords.count - 1 ? "\(word) " : word
                syllables.append(LyricSyllable(
                    id: wIdx,
                    start: cursor,
                    end: end,
                    text: display,
                    isBackground: false
                ))
                cursor = end
            }

            result.append(LyricLine(
                time: line.time,
                endTime: line.time + sungDuration,
                text: trimmed,
                syllables: syllables,
                isWordSynced: false
            ))
        }
        return result
    }

    /// Inserts blank instrumental break markers when there is a long vocal silence between lines.
    static func insertInstrumentalBreaks(into lines: [LyricLine], threshold: TimeInterval = 5.5) -> [LyricLine] {
        guard !lines.isEmpty else { return lines }
        var out: [LyricLine] = []
        out.reserveCapacity(lines.count + 4)

        for idx in lines.indices {
            let cur = lines[idx]
            out.append(cur)
            guard idx + 1 < lines.count, !cur.text.isEmpty else { continue }
            let next = lines[idx + 1]
            guard !next.text.isEmpty else { continue }
            let spokenEnd = max(cur.endTime, cur.syllables.map(\.end).max() ?? cur.time + 2.0)
            let gap = next.time - spokenEnd
            if gap >= threshold {
                let markerStart = spokenEnd + 0.35
                if markerStart < next.time - 1.5 {
                    out.append(LyricLine(
                        time: markerStart,
                        endTime: next.time,
                        text: "",
                        syllables: [],
                        isWordSynced: false
                    ))
                }
            }
        }
        return out
    }

    private static func weight(for word: String, isLastWord: Bool) -> Double {
        let sylCount = Double(estimateSyllables(in: word))
        let letters = word.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        let lower = word.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters)

        var w = sylCount * 1.0 + Double(max(0, letters - 3)) * 0.10
        if unstressedWords.contains(lower) {
            w *= 0.72
        }
        if let last = word.last {
            switch last {
            case ",", ";", "—", "-":
                w += 0.38
            case ".", "?", "!", "…":
                w += 0.55
            default:
                break
            }
        }
        if isLastWord {
            w += 0.45
        }
        return max(0.35, w)
    }

    static func estimateSyllables(in word: String) -> Int {
        // Treat CJK ideographs/kana/hangul characters as 1 syllable each.
        let cjkCount = word.unicodeScalars.filter { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3040...0x30FF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value)
        }.count
        if cjkCount > 0 { return max(1, cjkCount) }

        let cleaned = word.lowercased().filter { $0.isLetter && $0.isASCII }
        if cleaned.isEmpty { return 1 }
        if cleaned.count <= 3 { return 1 }

        let vowels: Set<Character> = ["a", "e", "i", "o", "u", "y"]
        var count = 0
        var prevVowel = false
        for ch in cleaned {
            let isV = vowels.contains(ch)
            if isV && !prevVowel {
                count += 1
            }
            prevVowel = isV
        }
        if cleaned.hasSuffix("e") && !cleaned.hasSuffix("le") && count > 1 {
            count -= 1
        }
        return max(1, count)
    }
}

// MARK: - Unified LRC, Enhanced LRC & TTML Parser

enum LRCParser {
    /// Parses standard `[mm:ss.xx]`, Enhanced LRC `<mm:ss.xx>`, or Apple Music TTML XML.
    static func parseAuto(_ raw: String) -> (lines: [LyricLine], isWordSynced: Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("<tt") || (trimmed.contains("<p") && trimmed.contains("begin=")) {
            let ttmlLines = TTMLParser.parse(trimmed)
            if !ttmlLines.isEmpty {
                let anyWordSynced = ttmlLines.contains(where: \.isWordSynced)
                let finalLines = anyWordSynced ? ttmlLines : VocalCadenceEngine.synthesizeSyllables(for: ttmlLines)
                return (VocalCadenceEngine.insertInstrumentalBreaks(into: finalLines), anyWordSynced)
            }
        }

        let isEnhanced = trimmed.range(of: #"<\d+:\d+(?:\.\d+)?>"#, options: .regularExpression) != nil
        if isEnhanced {
            let enhanced = parseEnhancedLRC(trimmed)
            if !enhanced.isEmpty {
                let finalLines = VocalCadenceEngine.synthesizeSyllables(for: enhanced)
                return (VocalCadenceEngine.insertInstrumentalBreaks(into: finalLines), enhanced.contains(where: \.isWordSynced))
            }
        }

        let standard = parseStandardLRC(trimmed)
        let adaptive = VocalCadenceEngine.synthesizeSyllables(for: standard)
        return (VocalCadenceEngine.insertInstrumentalBreaks(into: adaptive), false)
    }

    static func parse(_ lrc: String) -> [LyricLine] {
        parseAuto(lrc).lines
    }

    private static func parseStandardLRC(_ lrc: String) -> [LyricLine] {
        let regex = try! NSRegularExpression(pattern: #"\[(\d+):(\d+(?:\.\d+)?)\]"#)
        var out: [LyricLine] = []
        var shift = 0.0
        if let r = lrc.range(of: #"\[offset:\s*([+-]?\d+)\]"#, options: .regularExpression) {
            let num = lrc[r].filter { "+-0123456789".contains($0) }
            shift = (Double(num) ?? 0) / 1000
        }
        for raw in lrc.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            let ns = line as NSString
            let matches = regex.matches(in: line, range: NSRange(location: 0, length: ns.length))
            guard let last = matches.last else { continue }
            let text = ns.substring(from: last.range.location + last.range.length)
                .trimmingCharacters(in: .whitespaces)
            for m in matches {
                let mins = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let secs = Double(ns.substring(with: m.range(at: 2))) ?? 0
                out.append(LyricLine(time: max(0, mins * 60 + secs - shift), text: text))
            }
        }
        return out.sorted { $0.time < $1.time }
    }

    private static func parseEnhancedLRC(_ lrc: String) -> [LyricLine] {
        let lineTagRegex = try! NSRegularExpression(pattern: #"\[(\d+):(\d+(?:\.\d+)?)\]"#)
        let wordTagRegex = try! NSRegularExpression(pattern: #"<(\d+):(\d+(?:\.\d+)?)>"#)
        var shift = 0.0
        if let r = lrc.range(of: #"\[offset:\s*([+-]?\d+)\]"#, options: .regularExpression) {
            let num = lrc[r].filter { "+-0123456789".contains($0) }
            shift = (Double(num) ?? 0) / 1000
        }

        struct RawRow {
            let time: TimeInterval
            let content: String
        }
        var rawRows: [RawRow] = []
        for raw in lrc.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            let ns = line as NSString
            let lineMatches = lineTagRegex.matches(in: line, range: NSRange(location: 0, length: ns.length))
            guard let lastLineMatch = lineMatches.last else { continue }
            let content = ns.substring(from: lastLineMatch.range.location + lastLineMatch.range.length)
            for m in lineMatches {
                let mins = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let secs = Double(ns.substring(with: m.range(at: 2))) ?? 0
                rawRows.append(RawRow(time: max(0, mins * 60 + secs - shift), content: content))
            }
        }
        rawRows.sort { $0.time < $1.time }

        var out: [LyricLine] = []
        for idx in rawRows.indices {
            let row = rawRows[idx]
            let nextLineStart = idx + 1 < rawRows.count ? rawRows[idx + 1].time : row.time + 4.0
            let ns = row.content as NSString
            let wMatches = wordTagRegex.matches(in: row.content, range: NSRange(location: 0, length: ns.length))

            if wMatches.isEmpty {
                out.append(LyricLine(
                    time: row.time,
                    text: row.content.trimmingCharacters(in: .whitespaces),
                    isWordSynced: false
                ))
                continue
            }

            var spans: [(start: TimeInterval, text: String)] = []
            for (mIdx, m) in wMatches.enumerated() {
                let mins = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let secs = Double(ns.substring(with: m.range(at: 2))) ?? 0
                let start = max(0, mins * 60 + secs - shift)
                let textStart = m.range.location + m.range.length
                let textEnd = mIdx + 1 < wMatches.count ? wMatches[mIdx + 1].range.location : ns.length
                let seg = ns.substring(with: NSRange(location: textStart, length: max(0, textEnd - textStart)))
                if !seg.isEmpty {
                    let clean = seg.trimmingCharacters(in: .whitespaces)
                    if !clean.isEmpty {
                        spans.append((start: start, text: mIdx + 1 < wMatches.count ? "\(clean) " : clean))
                    }
                }
            }

            var syllables: [LyricSyllable] = []
            for sIdx in spans.indices {
                let start = spans[sIdx].start
                let rawEnd: TimeInterval
                if sIdx + 1 < spans.count {
                    rawEnd = spans[sIdx + 1].start
                } else {
                    let guess = start + max(0.35, Double(VocalCadenceEngine.estimateSyllables(in: spans[sIdx].text)) * 0.45)
                    rawEnd = min(nextLineStart, guess)
                }
                let end = max(start + 0.08, rawEnd)
                syllables.append(LyricSyllable(id: sIdx, start: start, end: end, text: spans[sIdx].text, isBackground: false))
            }

            let joined = syllables.map(\.text).joined().trimmingCharacters(in: .whitespaces)
            let endTime = syllables.last?.end ?? row.time
            out.append(LyricLine(
                time: row.time,
                endTime: endTime,
                text: joined,
                syllables: syllables,
                isWordSynced: !syllables.isEmpty
            ))
        }
        return out
    }
}

// MARK: - TTML XML Parser (Apple Music Time-Synced Format)

private final class TTMLParser: NSObject, XMLParserDelegate {
    private var lines: [LyricLine] = []
    private var inParagraph = false
    private var paragraphBegin: TimeInterval = 0
    private var paragraphEnd: TimeInterval = 0
    private var paragraphText = ""
    private var currentSyllables: [LyricSyllable] = []

    private var spanDepth = 0
    private var activeSpanBegin: TimeInterval?
    private var activeSpanEnd: TimeInterval?
    private var activeSpanBG = false
    private var activeSpanText = ""

    static func parse(_ xmlString: String) -> [LyricLine] {
        guard let data = xmlString.data(using: .utf8) else { return [] }
        let parserDelegate = TTMLParser()
        let xml = XMLParser(data: data)
        xml.delegate = parserDelegate
        guard xml.parse() else { return [] }
        return parserDelegate.lines.sorted { $0.time < $1.time }
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let localName = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
        if localName == "p" {
            inParagraph = true
            paragraphBegin = Self.parseTimestamp(attributeDict["begin"]) ?? 0
            paragraphEnd = Self.parseTimestamp(attributeDict["end"]) ?? (paragraphBegin + 3.0)
            paragraphText = ""
            currentSyllables = []
        } else if localName == "span" && inParagraph {
            spanDepth += 1
            let role = attributeDict["ttm:role"] ?? attributeDict["role"] ?? ""
            let isBG = role == "x-bg"
            if let b = Self.parseTimestamp(attributeDict["begin"]) {
                activeSpanBegin = b
                activeSpanEnd = Self.parseTimestamp(attributeDict["end"]) ?? max(b + 0.25, paragraphEnd)
                activeSpanBG = isBG || activeSpanBG
                activeSpanText = ""
            } else if isBG {
                activeSpanBG = true
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inParagraph else { return }
        if activeSpanBegin != nil {
            activeSpanText += string
        } else {
            // Preserve whitespace separators between spans on the preceding syllable.
            if string.contains(where: { $0.isWhitespace }) && !currentSyllables.isEmpty {
                let lastIdx = currentSyllables.count - 1
                let last = currentSyllables[lastIdx]
                if !last.text.hasSuffix(" ") {
                    currentSyllables[lastIdx] = LyricSyllable(
                        id: last.id,
                        start: last.start,
                        end: last.end,
                        text: last.text + " ",
                        isBackground: last.isBackground
                    )
                }
            }
            paragraphText += string
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let localName = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
        if localName == "span" && inParagraph {
            if let start = activeSpanBegin {
                let cleaned = activeSpanText.replacingOccurrences(of: "\n", with: "")
                if !cleaned.isEmpty {
                    let end = max(start + 0.05, activeSpanEnd ?? (start + 0.25))
                    currentSyllables.append(LyricSyllable(
                        id: currentSyllables.count,
                        start: start,
                        end: end,
                        text: cleaned,
                        isBackground: activeSpanBG
                    ))
                    paragraphText += cleaned
                }
            }
            activeSpanBegin = nil
            activeSpanEnd = nil
            activeSpanText = ""
            spanDepth = max(0, spanDepth - 1)
            if spanDepth == 0 {
                activeSpanBG = false
            }
        } else if localName == "p" && inParagraph {
            let finalText: String
            if !currentSyllables.isEmpty {
                finalText = currentSyllables.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                finalText = paragraphText.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            lines.append(LyricLine(
                time: paragraphBegin,
                endTime: max(paragraphEnd, currentSyllables.last?.end ?? paragraphBegin),
                text: finalText,
                syllables: currentSyllables,
                isWordSynced: !currentSyllables.isEmpty
            ))
            inParagraph = false
            spanDepth = 0
            activeSpanBG = false
        }
    }

    private static func parseTimestamp(_ raw: String?) -> TimeInterval? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if s.hasSuffix("s") {
            s.removeLast()
            return Double(s)
        }
        let parts = s.split(separator: ":").compactMap { Double($0) }
        switch parts.count {
        case 3: return parts[0] * 3600 + parts[1] * 60 + parts[2]
        case 2: return parts[0] * 60 + parts[1]
        case 1: return parts[0]
        default: return nil
        }
    }
}
