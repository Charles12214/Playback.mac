import Foundation
import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// Listens to Apple Music, Spotify Desktop, Spotify Connect (iPhone/Android/speakers),
/// and Playback Link (local Wi-Fi bridge), keeps an interpolated, drift-smoothed clock,
/// and publishes active line + word-level lyrics.
@MainActor
final class PlaybackManager: ObservableObject {
    @Published var track: TrackInfo?
    @Published var isPlaying = false
    @Published var lyrics: [LyricLine] = []
    private var rawLyrics: [LyricLine] = []
    @Published var lyricsSyncBadge: String = ""
    @Published var hasCustomLyrics = false

    /// User timing nudge in seconds (+ = lyrics appear earlier).
    @Published var lyricOffset: Double = UserDefaults.standard.double(forKey: "lyricOffset") {
        didSet { UserDefaults.standard.set(lyricOffset, forKey: "lyricOffset"); currentIndex = index(at: livePosition()) }
    }
    /// Strip "(backing vocals)" in brackets and background TTML spans from lines.
    @Published var hideBackingVocals: Bool = UserDefaults.standard.bool(forKey: "hideBacking") {
        didSet { UserDefaults.standard.set(hideBackingVocals, forKey: "hideBacking"); rebuildLyrics() }
    }
    @Published var lyricsLoading = false
    @Published var isScrubbing = false
    @Published var scrubPosition: TimeInterval = 0
    @Published var isBrowsingLyrics = false
    @Published var browseLinePosition: Double = 0
    @Published var browsePreviewPosition: TimeInterval = 0
    @Published var currentIndex: Int = -1

    private var browseSnapWorkItem: DispatchWorkItem?
    private var browseReturnWorkItem: DispatchWorkItem?

    /// Smoothly animated album-art accent colours (sRGB 0...1).
    @Published var tintA = ArtworkService.neutral.0
    @Published var tintB = ArtworkService.neutral.1
    private var targetA = ArtworkService.neutral.0
    private var targetB = ArtworkService.neutral.1
    private var artworkTask: Task<Void, Never>?

    let spotifyConnect = SpotifyConnectService()
    let playbackLink = PlaybackLinkServer()

    private struct SourceSnapshot {
        var track: TrackInfo
        var isPlaying: Bool
        var position: TimeInterval
        var anchorDate: Date
        var updatedAt: Date

        func extrapolatedPosition(at date: Date = Date()) -> TimeInterval {
            let p = isPlaying ? position + date.timeIntervalSince(anchorDate) : position
            return track.duration > 0 ? min(max(0, p), track.duration) : max(0, p)
        }
    }

    private var localSnapshot: SourceSnapshot?
    private var spotifyConnectSnapshot: SourceSnapshot?
    private var playbackLinkSnapshot: SourceSnapshot?
    private var activeChannel: ChannelKind? = nil

    private enum ChannelKind: Equatable {
        case local, spotifyConnect, playbackLink
    }

    // Clock anchor (views read it smoothly through TimelineView).
    private(set) var anchorPosition: TimeInterval = 0
    private(set) var anchorDate = Date()
    private var ticker: Timer?
    private var syncTimer: Timer?
    private var lyricsTask: Task<Void, Never>?
    private let scriptQueue = DispatchQueue(label: "playback.applescript")

    /// Lyrics appear slightly early to match display/perceptual beat latency.
    private let lookahead: TimeInterval = 0.10

    init() {
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.Music.playerInfo"), object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated { self?.handleLocalNotification(n.userInfo, source: .appleMusic) }
        }
        dnc.addObserver(forName: .init("com.spotify.client.PlaybackStateChanged"), object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated { self?.handleLocalNotification(n.userInfo, source: .spotify) }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] n in
            MainActor.assumeIsolated {
                guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let bid = app.bundleIdentifier else { return }
                if (bid == "com.apple.Music" && self?.localSnapshot?.track.source == .appleMusic)
                    || (bid == "com.spotify.client" && self?.localSnapshot?.track.source == .spotify) {
                    self?.localSnapshot = nil
                    self?.reconcileActiveSource(forceClockSync: true)
                }
            }
        }

        spotifyConnect.onRemoteUpdate = { [weak self] track, playing, pos, sampledAt in
            guard let self else { return }
            if let track {
                self.spotifyConnectSnapshot = SourceSnapshot(
                    track: track,
                    isPlaying: playing,
                    position: pos,
                    anchorDate: sampledAt,
                    updatedAt: Date()
                )
            } else {
                self.spotifyConnectSnapshot = nil
            }
            self.reconcileActiveSource()
        }

        playbackLink.onRemoteUpdate = { [weak self] track, playing, pos, sampledAt in
            guard let self else { return }
            if let track {
                self.playbackLinkSnapshot = SourceSnapshot(
                    track: track,
                    isPlaying: playing,
                    position: pos,
                    anchorDate: sampledAt,
                    updatedAt: Date()
                )
            } else {
                self.playbackLinkSnapshot = nil
            }
            self.reconcileActiveSource()
        }

        ticker = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        syncTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.resync() }
        }

        pollRunningLocalPlayersOnLaunch()
    }

    // MARK: Clock

    func livePosition(at date: Date = Date()) -> TimeInterval {
        let p = isPlaying ? anchorPosition + date.timeIntervalSince(anchorDate) : anchorPosition
        guard let d = track?.duration, d > 0 else { return max(0, p) }
        return min(max(0, p), d)
    }

    /// Position used for lyric timing (real clock + user offset).
    func lyricPosition(at date: Date = Date()) -> TimeInterval { livePosition(at: date) + lyricOffset }

    private func index(at position: TimeInterval) -> Int {
        lyrics.lastIndex(where: { $0.time <= position + lyricOffset + lookahead }) ?? -1
    }

    private func rebuildLyrics() {
        guard hideBackingVocals else {
            lyrics = rawLyrics
            currentIndex = index(at: livePosition())
            clampOrEndLyricBrowse()
            return
        }
        lyrics = rawLyrics.map { l in
            var filteredSyls = l.syllables.filter { !$0.isBackground }
            var strippedText = l.text
            if l.isWordSynced && !filteredSyls.isEmpty {
                strippedText = filteredSyls.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                strippedText = strippedText
                    .replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                filteredSyls = []
            }
            return LyricLine(
                time: l.time,
                endTime: l.endTime,
                text: strippedText,
                syllables: filteredSyls,
                isWordSynced: l.isWordSynced && !filteredSyls.isEmpty
            )
        }
        if lyrics.contains(where: { !$0.text.isEmpty && $0.syllables.isEmpty }) {
            lyrics = VocalCadenceEngine.synthesizeSyllables(for: lyrics)
        }
        currentIndex = index(at: livePosition())
        clampOrEndLyricBrowse()
    }

    private func clampOrEndLyricBrowse() {
        guard isBrowsingLyrics else { return }
        if lyrics.isEmpty {
            endLyricBrowse(animated: false)
        } else {
            browseLinePosition = min(max(0, browseLinePosition), Double(lyrics.count - 1))
            browsePreviewPosition = previewPosition(forLinePosition: browseLinePosition)
        }
    }

    private func tick() {
        let idx = index(at: livePosition())
        if idx != currentIndex { currentIndex = idx }
        if tintA != targetA || tintB != targetB {
            func step(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SIMD3<Double> {
                let d = b - a
                return (d * d).sum() < 1e-6 ? b : a + d * 0.07
            }
            tintA = step(tintA, targetA)
            tintB = step(tintB, targetB)
        }
    }

    private func loadArtwork(for t: TrackInfo) {
        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            let p = await ArtworkService.palette(for: t)
            guard !Task.isCancelled, let self else { return }
            self.targetA = p?.0 ?? ArtworkService.neutral.0
            self.targetB = p?.1 ?? ArtworkService.neutral.1
        }
    }

    private func setAnchor(_ pos: TimeInterval, at date: Date = Date()) {
        anchorPosition = pos
        anchorDate = date
        currentIndex = index(at: livePosition(at: date))
    }

    private func applySmoothedPosition(_ sampledPos: TimeInterval, at sampledDate: Date, force: Bool) {
        let expected = livePosition(at: sampledDate)
        let drift = sampledPos - expected
        if force || abs(drift) > 0.85 || (!isPlaying && abs(drift) > 0.20) {
            setAnchor(sampledPos, at: sampledDate)
        } else if activeChannel != .local && isPlaying {
            // Remote phone heartbeats arrive asynchronously; ignore small jitter and blend gently.
            if drift < 0 && drift > -0.35 { return }
            if abs(drift) < 0.15 { return }
            setAnchor(expected + drift * 0.25, at: sampledDate)
        } else if abs(drift) > 0.08 {
            setAnchor(expected + drift * 0.35, at: sampledDate)
        }
    }

    // MARK: Multi-Source Reconciliation

    private func reconcileActiveSource(forceClockSync: Bool = false) {
        let chosen: (kind: ChannelKind, snapshot: SourceSnapshot)?

        if let local = localSnapshot, local.isPlaying {
            chosen = (.local, local)
        } else {
            let remotes: [(ChannelKind, SourceSnapshot)] = [
                spotifyConnectSnapshot.map { (.spotifyConnect, $0) },
                playbackLinkSnapshot.map { (.playbackLink, $0) }
            ].compactMap { $0 }

            let playingRemote = remotes
                .filter { $0.1.isPlaying }
                .max { $0.1.updatedAt < $1.1.updatedAt }

            if let playingRemote {
                chosen = playingRemote
            } else if let local = localSnapshot {
                chosen = (.local, local)
            } else if let recentRemote = remotes.max(by: { $0.1.updatedAt < $1.1.updatedAt }) {
                chosen = recentRemote
            } else {
                chosen = nil
            }
        }

        guard let chosen else {
            activeChannel = nil
            track = nil
            isPlaying = false
            lyrics = []
            rawLyrics = []
            lyricsSyncBadge = ""
            currentIndex = -1
            endLyricBrowse(animated: false)
            targetA = ArtworkService.neutral.0
            targetB = ArtworkService.neutral.1
            return
        }

        let snap = chosen.snapshot
        let prevTrack = track
        let prevChannel = activeChannel
        let playStateChanged = (isPlaying != snap.isPlaying)
        let isNewSong = prevTrack.map { !$0.sameSong(as: snap.track) } ?? true

        var mergedTrack = snap.track
        if !isNewSong, let prev = prevTrack {
            if mergedTrack.artworkURL == nil { mergedTrack.artworkURL = prev.artworkURL }
            if mergedTrack.artworkData == nil { mergedTrack.artworkData = prev.artworkData }
        }

        activeChannel = chosen.kind
        isPlaying = snap.isPlaying
        track = mergedTrack

        if isNewSong {
            endLyricBrowse(animated: false)
            setAnchor(snap.position, at: snap.anchorDate)
            loadLyrics(for: mergedTrack)
            loadArtwork(for: mergedTrack)
        } else {
            let hasFreshArtwork = (snap.track.artworkURL != nil && snap.track.artworkURL != prevTrack?.artworkURL)
                || (snap.track.artworkData != nil && snap.track.artworkData != prevTrack?.artworkData)
            if prevChannel != chosen.kind || hasFreshArtwork {
                loadArtwork(for: mergedTrack)
            }
            applySmoothedPosition(
                snap.position,
                at: snap.anchorDate,
                force: forceClockSync || playStateChanged || prevChannel != chosen.kind
            )
        }
    }

    // MARK: Local Notifications & Startup Probe

    private func handleLocalNotification(_ info: [AnyHashable: Any]?, source: MusicSource) {
        guard let info else { return }
        let stateStr = info["Player State"] as? String ?? ""
        if stateStr == "Stopped" {
            if localSnapshot?.track.source == source {
                localSnapshot = nil
                reconcileActiveSource(forceClockSync: true)
            }
            return
        }
        let playing = stateStr == "Playing"
        let durKey = source == .appleMusic ? "Total Time" : "Duration"
        let title = info["Name"] as? String ?? ""
        guard !title.isEmpty else { return }

        let t = TrackInfo(
            title: title,
            artist: info["Artist"] as? String ?? "",
            album: info["Album"] as? String ?? "",
            duration: ((info[durKey] as? NSNumber)?.doubleValue ?? 0) / 1000,
            source: source
        )

        let pos = (info["Playback Position"] as? NSNumber)?.doubleValue ?? (localSnapshot?.track.sameSong(as: t) == true ? livePosition() : 0)
        localSnapshot = SourceSnapshot(
            track: t,
            isPlaying: playing,
            position: pos,
            anchorDate: Date(),
            updatedAt: Date()
        )
        reconcileActiveSource(forceClockSync: info["Playback Position"] != nil)
        if activeChannel == .local {
            resync(force: true)
        }
    }

    private func pollRunningLocalPlayersOnLaunch() {
        scriptQueue.async { [weak self] in
            if let snapshot = Self.queryInitialLocalPlayer(bundleId: "com.apple.Music", appName: "Music", source: .appleMusic)
                ?? Self.queryInitialLocalPlayer(bundleId: "com.spotify.client", appName: "Spotify", source: .spotify) {
                let sampledAt = Date()
                DispatchQueue.main.async {
                    guard let self else { return }
                    MainActor.assumeIsolated {
                        guard self.localSnapshot == nil else { return }
                        self.localSnapshot = SourceSnapshot(
                            track: snapshot.track,
                            isPlaying: snapshot.isPlaying,
                            position: snapshot.position,
                            anchorDate: sampledAt,
                            updatedAt: sampledAt
                        )
                        self.reconcileActiveSource(forceClockSync: true)
                    }
                }
            }
        }
    }

    private nonisolated static func queryInitialLocalPlayer(
        bundleId: String,
        appName: String,
        source: MusicSource
    ) -> (track: TrackInfo, isPlaying: Bool, position: TimeInterval)? {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).isEmpty else { return nil }
        let script = """
        tell application "\(appName)"
            if player state is playing or player state is paused then
                set isP to (player state is playing)
                set tName to name of current track
                set tArtist to artist of current track
                set tAlbum to album of current track
                set tDur to duration of current track
                set tPos to player position
                return (isP as string) & "\n" & tName & "\n" & tArtist & "\n" & tAlbum & "\n" & (tDur as string) & "\n" & (tPos as string)
            end if
        end tell
        """
        var err: NSDictionary?
        guard let result = NSAppleScript(source: script)?.executeAndReturnError(&err),
              err == nil,
              let raw = result.stringValue else { return nil }
        let parts = raw.components(separatedBy: "\n")
        guard parts.count >= 6, !parts[1].isEmpty else { return nil }
        let isPlaying = parts[0].trimmingCharacters(in: .whitespacesAndNewlines) == "true"
        var dur = Double(parts[4].replacingOccurrences(of: ",", with: ".")) ?? 0
        if source == .spotify && dur > 1000 { dur /= 1000.0 }
        let pos = Double(parts[5].replacingOccurrences(of: ",", with: ".")) ?? 0
        let info = TrackInfo(title: parts[1], artist: parts[2], album: parts[3], duration: dur, source: source)
        return (info, isPlaying, pos)
    }

    // MARK: Lyrics Loading & Overrides

    func reloadLyrics() { if let t = track { loadLyrics(for: t, useCache: false) } }

    /// Use the given `.lrc` / `.ttml` text for the current song (remembered on disk).
    @discardableResult
    func setCustomLyrics(_ text: String) -> Bool {
        guard let t = track, !LRCParser.parseAuto(text).lines.isEmpty else { NSSound.beep(); return false }
        LyricsStore.save(text, for: t)
        loadLyrics(for: t, useCache: false)
        return true
    }

    func removeCustomLyrics() {
        guard let t = track else { return }
        LyricsStore.remove(for: t)
        loadLyrics(for: t, useCache: false)
    }

    func importLyricsFromFile() {
        guard track != nil else { return }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.message = "Choose a synced lyrics file (.lrc or .ttml) for this song"
        var types: [UTType] = [.xml, .plainText]
        if let lrcType = UTType(filenameExtension: "lrc") { types.insert(lrcType, at: 0) }
        if let ttmlType = UTType(filenameExtension: "ttml") { types.insert(ttmlType, at: 0) }
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url,
           let text = try? String(contentsOf: url, encoding: .utf8) { setCustomLyrics(text) }
    }

    func importLyricsFromClipboard() {
        if let text = NSPasteboard.general.string(forType: .string) { setCustomLyrics(text) } else { NSSound.beep() }
    }

    private func loadLyrics(for t: TrackInfo, useCache: Bool = true) {
        hasCustomLyrics = LyricsStore.exists(for: t)
        endLyricBrowse(animated: false)
        lyrics = []
        rawLyrics = []
        lyricsSyncBadge = ""
        currentIndex = -1
        lyricsLoading = true
        lyricsTask?.cancel()
        lyricsTask = Task { [weak self] in
            let result = await LyricsService.shared.lyrics(for: t, useCache: useCache)
            guard !Task.isCancelled, let self else { return }
            self.rawLyrics = result.lines
            self.lyricsSyncBadge = result.sourceLabel
            self.lyricsLoading = false
            self.rebuildLyrics()
        }
    }

    // MARK: Playback & Scrubbing Controls

    func togglePlayPause() {
        guard let t = track else { return }
        let wasPlaying = isPlaying
        isPlaying.toggle()
        if isPlaying {
            anchorDate = Date()
        } else {
            anchorPosition = livePosition()
            anchorDate = Date()
        }

        switch t.source {
        case .appleMusic, .spotify:
            let app = t.source == .appleMusic ? "Music" : "Spotify"
            if var snap = localSnapshot {
                snap.isPlaying = isPlaying
                snap.position = anchorPosition
                snap.anchorDate = anchorDate
                localSnapshot = snap
            }
            scriptQueue.async {
                NSAppleScript(source: "tell application \"\(app)\" to playpause")?.executeAndReturnError(nil)
            }
        case .spotifyConnect:
            spotifyConnect.togglePlayPause(isCurrentlyPlaying: wasPlaying)
        case .playbackLink:
            if var snap = playbackLinkSnapshot {
                snap.isPlaying = isPlaying
                snap.position = anchorPosition
                snap.anchorDate = anchorDate
                playbackLinkSnapshot = snap
            }
            playbackLink.sendCommand(wasPlaying ? "pause" : "play")
        }
    }

    func nextTrack() {
        guard let t = track else { return }
        switch t.source {
        case .appleMusic, .spotify:
            let app = t.source == .appleMusic ? "Music" : "Spotify"
            scriptQueue.async {
                NSAppleScript(source: "tell application \"\(app)\" to next track")?.executeAndReturnError(nil)
            }
        case .spotifyConnect:
            spotifyConnect.nextTrack()
        case .playbackLink:
            playbackLink.sendCommand("next")
        }
    }

    func previousTrack() {
        guard let t = track else { return }
        switch t.source {
        case .appleMusic, .spotify:
            let app = t.source == .appleMusic ? "Music" : "Spotify"
            scriptQueue.async {
                NSAppleScript(source: "tell application \"\(app)\" to previous track")?.executeAndReturnError(nil)
            }
        case .spotifyConnect:
            spotifyConnect.previousTrack()
        case .playbackLink:
            playbackLink.sendCommand("previous")
        }
    }

    func seek(to position: TimeInterval) {
        guard let t = track else { return }
        let pos = min(max(0, position), max(t.duration, 0))
        setAnchor(pos)

        switch t.source {
        case .appleMusic, .spotify:
            let app = t.source == .appleMusic ? "Music" : "Spotify"
            scriptQueue.async {
                NSAppleScript(source: "tell application \"\(app)\" to set player position to \(pos)")?.executeAndReturnError(nil)
            }
        case .spotifyConnect:
            spotifyConnect.seek(to: pos)
        case .playbackLink:
            if var snap = playbackLinkSnapshot {
                snap.position = pos
                snap.anchorDate = Date()
                playbackLinkSnapshot = snap
            }
            playbackLink.sendCommand("seek", position: pos)
        }
    }

    // MARK: Interactive Lyric Scroll & Click-to-Seek

    func previewPosition(forLinePosition pos: Double) -> TimeInterval {
        guard !lyrics.isEmpty else { return 0 }
        let clamped = min(max(0, pos), Double(lyrics.count - 1))
        let lo = Int(floor(clamped))
        let hi = min(lyrics.count - 1, lo + 1)
        let frac = clamped - Double(lo)
        let rawTime = lyrics[lo].time + (lyrics[hi].time - lyrics[lo].time) * frac
        let adjusted = max(0, rawTime - lyricOffset)
        if let dur = track?.duration, dur > 0 {
            return min(adjusted, dur)
        }
        return adjusted
    }

    func nearestPlayableLyricIndex(to pos: Double) -> Int {
        guard !lyrics.isEmpty else { return 0 }
        let idx = min(max(0, Int(pos.rounded())), lyrics.count - 1)
        if !lyrics[idx].text.isEmpty { return idx }
        for d in 1..<lyrics.count {
            let up = idx - d
            if up >= 0, !lyrics[up].text.isEmpty { return up }
            let down = idx + d
            if down < lyrics.count, !lyrics[down].text.isEmpty { return down }
        }
        return idx
    }

    func handleLyricScroll(
        deltaY: CGFloat,
        isPrecise: Bool,
        rowHeight: CGFloat,
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase
    ) {
        guard !lyrics.isEmpty, !isScrubbing else { return }

        if !isBrowsingLyrics {
            if (phase == .ended || phase == .cancelled) && momentumPhase == [] { return }
            if momentumPhase == .ended || momentumPhase == .cancelled { return }
            if abs(deltaY) < 0.01 { return }
            browseLinePosition = Double(max(0, min(lyrics.count - 1, currentIndex)))
            browsePreviewPosition = previewPosition(forLinePosition: browseLinePosition)
            isBrowsingLyrics = true
        }

        let lineDelta: Double
        if isPrecise {
            lineDelta = Double(-deltaY) / Double(max(rowHeight, 36))
        } else {
            lineDelta = min(max(Double(-deltaY) * 0.45, -3.5), 3.5)
        }

        if abs(lineDelta) > 0.0001 {
            browseLinePosition = min(max(0, browseLinePosition + lineDelta), Double(lyrics.count - 1))
            browsePreviewPosition = previewPosition(forLinePosition: browseLinePosition)
        }

        browseSnapWorkItem?.cancel()
        browseReturnWorkItem?.cancel()

        let snapDelay: TimeInterval?
        if momentumPhase == .ended || momentumPhase == .cancelled {
            snapDelay = 0.02
        } else if phase == .ended || phase == .cancelled {
            snapDelay = 0.14
        } else if !isPrecise && phase == [] && momentumPhase == [] {
            snapDelay = 0.18
        } else {
            snapDelay = nil
        }

        if let snapDelay {
            let snapWork = DispatchWorkItem { [weak self] in
                guard let self, self.isBrowsingLyrics, !self.lyrics.isEmpty else { return }
                let target = Double(self.nearestPlayableLyricIndex(to: self.browseLinePosition))
                withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                    self.browseLinePosition = target
                    self.browsePreviewPosition = self.previewPosition(forLinePosition: target)
                }
            }
            browseSnapWorkItem = snapWork
            DispatchQueue.main.asyncAfter(deadline: .now() + snapDelay, execute: snapWork)
        }

        let returnWork = DispatchWorkItem { [weak self] in
            self?.endLyricBrowse(animated: true)
        }
        browseReturnWorkItem = returnWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: returnWork)
    }

    func seekToLyric(at index: Int) {
        guard lyrics.indices.contains(index) else { return }
        browseSnapWorkItem?.cancel()
        browseSnapWorkItem = nil
        browseReturnWorkItem?.cancel()
        browseReturnWorkItem = nil
        withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) {
            isBrowsingLyrics = false
        }
        let target = max(0, lyrics[index].time - lyricOffset)
        seek(to: target)
        currentIndex = index
    }

    func endLyricBrowse(animated: Bool = true) {
        browseSnapWorkItem?.cancel()
        browseSnapWorkItem = nil
        browseReturnWorkItem?.cancel()
        browseReturnWorkItem = nil
        guard isBrowsingLyrics else { return }
        if animated {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                isBrowsingLyrics = false
            }
        } else {
            isBrowsingLyrics = false
        }
    }

    // MARK: Seek / skip detection (local players)

    private func resync(force: Bool = false) {
        guard let t = track, (activeChannel == .local), isPlaying || force else { return }
        let source = t.source
        guard source == .appleMusic || source == .spotify else { return }
        let t0 = Date()
        scriptQueue.async { [weak self] in
            guard let pos = Self.readPosition(source) else { return }
            let t1 = Date()
            let sampled = t0.addingTimeInterval(t1.timeIntervalSince(t0) / 2)
            DispatchQueue.main.async {
                guard let self else { return }
                MainActor.assumeIsolated {
                    guard self.activeChannel == .local else { return }
                    self.applySmoothedPosition(pos, at: sampled, force: force)
                }
            }
        }
    }

    private nonisolated static func readPosition(_ source: MusicSource) -> TimeInterval? {
        let (bundle, app): (String, String)
        switch source {
        case .appleMusic: (bundle, app) = ("com.apple.Music", "Music")
        case .spotify: (bundle, app) = ("com.spotify.client", "Spotify")
        case .spotifyConnect, .playbackLink: return nil
        }
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty else { return nil }
        var err: NSDictionary?
        let r = NSAppleScript(source: "tell application \"\(app)\" to return player position")?
            .executeAndReturnError(&err)
        return err == nil ? r?.doubleValue : nil
    }

    // MARK: Display helpers

    var statusText: String {
        if track == nil { return "Play something in Apple Music, Spotify, or a linked device" }
        if lyricsLoading { return "Finding lyrics…" }
        if lyrics.isEmpty { return "No synced lyrics for this track" }
        return ""
    }
}
