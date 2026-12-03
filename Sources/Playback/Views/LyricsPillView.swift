import SwiftUI
import AppKit

struct WindowDragArea: NSViewRepresentable {
    var isScrollEnabled: Bool = false
    var onScroll: (CGFloat, Bool, NSEvent.Phase, NSEvent.Phase) -> Void = { _, _, _, _ in }

    func makeNSView(context: Context) -> WindowDragNSView {
        let v = WindowDragNSView()
        v.isScrollEnabled = isScrollEnabled
        v.onScroll = onScroll
        return v
    }

    func updateNSView(_ nsView: WindowDragNSView, context: Context) {
        nsView.isScrollEnabled = isScrollEnabled
        nsView.onScroll = onScroll
    }
}

final class WindowDragNSView: NSView {
    var isScrollEnabled = false
    var onScroll: ((CGFloat, Bool, NSEvent.Phase, NSEvent.Phase) -> Void)?
    private nonisolated(unsafe) var scrollMonitor: Any?

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil && scrollMonitor == nil {
            scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                let eventWindowNumber = event.windowNumber
                let dx = event.scrollingDeltaX
                let dy = event.scrollingDeltaY
                let isPrecise = event.hasPreciseScrollingDeltas
                let phase = event.phase
                let momentumPhase = event.momentumPhase

                let shouldConsume = MainActor.assumeIsolated { () -> Bool in
                    guard let self,
                          let win = self.window,
                          win.windowNumber == eventWindowNumber,
                          self.isScrollEnabled else {
                        return false
                    }
                    let isEnded = (phase == .ended || phase == .cancelled)
                        && (momentumPhase == [] || momentumPhase == .ended || momentumPhase == .cancelled)
                    if !isEnded && abs(dx) > abs(dy) * 1.5 {
                        return false
                    }
                    self.onScroll?(dy, isPrecise, phase, momentumPhase)
                    return true
                }
                return shouldConsume ? nil : event
            }
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, let monitor = scrollMonitor {
            NSEvent.removeMonitor(monitor)
            scrollMonitor = nil
        }
        super.viewWillMove(toWindow: newWindow)
    }

    deinit {
        if let monitor = scrollMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}

func formatTime(_ t: TimeInterval) -> String {
    let s = Int(max(0, t))
    let mins = s / 60
    let secs = s % 60
    return String(format: "%d:%02d", mins, secs)
}

struct HUDSpec {
    var width: CGFloat, rowH: CGFloat, rows: CGFloat, font: CGFloat, corner: CGFloat, showTitle: Bool
    var height: CGFloat { rowH * rows + 32 + (showTitle ? 20 : 0) }
}

enum HUDSize: String, CaseIterable, Identifiable {
    case compact = "Small (widget size)", standard = "Medium", large = "Large"
    var id: String { rawValue }
    var spec: HUDSpec {
        switch self {
        case .compact:  return HUDSpec(width: 364, rowH: 40, rows: 2.95, font: 17, corner: 24, showTitle: true)
        case .standard: return HUDSpec(width: 560, rowH: 62, rows: 3.0, font: 26, corner: 30, showTitle: true)
        case .large:    return HUDSpec(width: 700, rowH: 82, rows: 3.8, font: 34, corner: 36, showTitle: true)
        }
    }
}

private struct HUDSpecKey: EnvironmentKey { static let defaultValue = HUDSize.standard.spec }
extension EnvironmentValues {
    var hudSpec: HUDSpec { get { self[HUDSpecKey.self] } set { self[HUDSpecKey.self] = newValue } }
}

struct LyricsPillView: View {
    @Environment(\.hudSpec) private var spec
    @ObservedObject var pm: PlaybackManager
    @State private var isHoveringScrubber = false

    var body: some View {
        ZStack(alignment: .top) {
            // Window drag layer + local scroll-wheel listener over the HUD
            WindowDragArea(
                isScrollEnabled: !pm.lyrics.isEmpty && !pm.isScrubbing,
                onScroll: { deltaY, isPrecise, phase, momentumPhase in
                    pm.handleLyricScroll(
                        deltaY: deltaY,
                        isPrecise: isPrecise,
                        rowHeight: spec.rowH,
                        phase: phase,
                        momentumPhase: momentumPhase
                    )
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(!pm.isScrubbing && !pm.isBrowsingLyrics)

            VStack(spacing: 4) {
                // Top scrubber track / wave handle (top 24 pt): dedicated click-or-drag scrubbing zone & scroll-preview readout
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !(isHoveringScrubber && !pm.isScrubbing && !pm.isBrowsingLyrics))) { ctx in
                    GeometryReader { topGeo in
                        let dur = max(pm.track?.duration ?? 0, 1)
                        let activePos = pm.isScrubbing
                            ? pm.scrubPosition
                            : (pm.isBrowsingLyrics ? pm.browsePreviewPosition : pm.livePosition(at: ctx.date))
                        let frac = min(max(0, CGFloat(activePos / dur)), 1)
                        let showRail = (pm.track?.duration ?? 0) > 0 && (isHoveringScrubber || pm.isScrubbing || pm.isBrowsingLyrics)

                        ZStack(alignment: .leading) {
                            Color.clear
                            if showRail {
                                HStack(spacing: 8) {
                                    if pm.isBrowsingLyrics {
                                        Text(formatTime(activePos))
                                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                                            .monospacedDigit()
                                            .foregroundStyle(.white.opacity(0.85))
                                    }
                                    GeometryReader { barGeo in
                                        Capsule()
                                            .fill(Color.white.opacity(0.18))
                                            .frame(height: (pm.isScrubbing || pm.isBrowsingLyrics) ? 5 : 3.5)
                                            .overlay(alignment: .leading) {
                                                Capsule()
                                                    .fill(Color.white.opacity(0.85))
                                                    .frame(width: max(6, barGeo.size.width * frac))
                                            }
                                            .frame(maxHeight: .infinity, alignment: .center)
                                    }
                                    if pm.isBrowsingLyrics {
                                        Text(formatTime(dur))
                                            .font(.system(size: 10, weight: .medium, design: .rounded))
                                            .monospacedDigit()
                                            .foregroundStyle(.white.opacity(0.48))
                                    }
                                }
                                .transition(.opacity)
                            }
                        }
                        .animation(.easeOut(duration: 0.16), value: showRail)
                        .contentShape(Rectangle())
                        .onHover { hovering in
                            isHoveringScrubber = hovering
                        }
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { val in
                                    guard let dur = pm.track?.duration, dur > 0 else { return }
                                    if pm.isBrowsingLyrics {
                                        pm.endLyricBrowse(animated: false)
                                    }
                                    if !pm.isScrubbing {
                                        withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                                            pm.isScrubbing = true
                                        }
                                    }
                                    let fraction = min(max(0, val.location.x / topGeo.size.width), 1)
                                    pm.scrubPosition = Double(fraction) * dur
                                }
                                .onEnded { val in
                                    guard let dur = pm.track?.duration, dur > 0 else { return }
                                    let fraction = min(max(0, val.location.x / topGeo.size.width), 1)
                                    let target = Double(fraction) * dur
                                    pm.seek(to: target)
                                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                        pm.isScrubbing = false
                                    }
                                }
                        )
                    }
                }
                .frame(height: 24)

                // Main lyrics or Scrubbing Timestamp HUD
                ZStack {
                    if pm.isScrubbing {
                        VStack(spacing: 2) {
                            Text(formatTime(pm.scrubPosition))
                                .font(.system(size: spec.font * 1.6, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                            if let dur = pm.track?.duration, dur > 0 {
                                Text("of \(formatTime(dur))")
                                    .font(.system(size: spec.font * 0.55, weight: .medium, design: .rounded))
                                    .foregroundStyle(.white.opacity(0.6))
                            }
                        }
                        .transition(.asymmetric(insertion: .scale(scale: 0.9).combined(with: .opacity),
                                                removal: .scale(scale: 0.9).combined(with: .opacity)))
                    } else {
                        ZStack {
                            if pm.lyrics.isEmpty {
                                Text(pm.statusText)
                                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 12)
                            } else {
                                LyricsStack(pm: pm)
                            }
                        }
                        .transition(.opacity)
                    }
                }
                .frame(height: spec.rowH * spec.rows - 24)
                .animation(.spring(response: 0.35, dampingFraction: 0.8), value: pm.isScrubbing)
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0),
                                             .init(color: .black, location: 0.2),
                                             .init(color: .black, location: 0.8),
                                             .init(color: .clear, location: 1)],
                                     startPoint: .top, endPoint: .bottom))

                if spec.showTitle {
                    BottomControlsBar(pm: pm)
                }
            }
            .padding(.horizontal, 28).padding(.vertical, 16)
        }
        .frame(width: spec.width, height: spec.height)
        .background { GlassFlowBackground(pm: pm) }
    }
}

// MARK: - Glass Flow progress background

struct GlassFlowBackground: View {
    @Environment(\.hudSpec) private var spec
    private var a: Color { Color(.sRGB, red: pm.tintA.x, green: pm.tintA.y, blue: pm.tintA.z) }
    private var b: Color { Color(.sRGB, red: pm.tintB.x, green: pm.tintB.y, blue: pm.tintB.z) }
    @ObservedObject var pm: PlaybackManager

    var body: some View {
        ZStack {
            baseGlass
            LinearGradient(colors: [a.opacity(0.16), b.opacity(0.10)], startPoint: .topLeading, endPoint: .bottomTrailing)
                .clipShape(RoundedRectangle(cornerRadius: spec.corner, style: .continuous))
                .allowsHitTesting(false)
            TimelineView(.animation) { ctx in
                let dur = max(pm.track?.duration ?? 0, 1)
                let activePos = pm.isScrubbing
                    ? pm.scrubPosition
                    : (pm.isBrowsingLyrics ? pm.browsePreviewPosition : pm.livePosition(at: ctx.date))
                let f = CGFloat(activePos / dur)
                let t = ctx.date.timeIntervalSinceReferenceDate
                GeometryReader { geo in
                    let w = geo.size.width
                    wave(w: w, front: w * f - 24, feather: 280, opacity: 0.10, tint: a)
                    let h = geo.size.height
                    let front = w * f
                    let body = WaveEdge(front: front, t: t, amp: 10, height: h, closed: true)
                    body.fill(LinearGradient(colors: [b.opacity(0.0), b.opacity(0.22)],
                                             startPoint: UnitPoint(x: max(0, (front - 150) / w), y: 0.5),
                                             endPoint: UnitPoint(x: max(0.001, front / w), y: 0.5)))
                        .blur(radius: 10)
                    WaveEdge(front: front - 6, t: t * 0.8 + 2, amp: 7, height: h, closed: false)
                        .stroke(b.opacity(0.30), style: StrokeStyle(lineWidth: 10, lineCap: .round))
                        .blur(radius: 9)
                    WaveEdge(front: front, t: t, amp: 10, height: h, closed: false)
                        .stroke(LinearGradient(colors: [a.opacity(0.08), a.opacity(0.55), a.opacity(0.08)],
                                               startPoint: .top, endPoint: .bottom),
                                style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .blur(radius: 1.6)
                        .opacity(f > 0.003 ? 1 : 0)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: spec.corner, style: .continuous))
            .allowsHitTesting(false)
        }
    }

    private func wave(w: CGFloat, front: CGFloat, feather: CGFloat, opacity: Double, tint: Color) -> some View {
        let end = min(1, max(0, front / w))
        let start = min(end, max(0, (front - feather) / w))
        return LinearGradient(colors: [tint.opacity(opacity * 0.6), tint.opacity(opacity)],
                              startPoint: .top, endPoint: .bottom)
            .mask(LinearGradient(stops: [.init(color: .black, location: 0),
                                         .init(color: .black, location: start),
                                         .init(color: .clear, location: max(end, start + 0.0001)),
                                         .init(color: .clear, location: 1)],
                                 startPoint: .leading, endPoint: .trailing))
    }

    @ViewBuilder private var baseGlass: some View {
        if #available(macOS 26, *) {
            Color.clear.glassEffect(.regular, in: .rect(cornerRadius: spec.corner))
        } else {
            RoundedRectangle(cornerRadius: spec.corner, style: .continuous).fill(.ultraThinMaterial)
        }
    }
}

// MARK: - Physics Lyric Stack

struct LyricsStack: View {
    @Environment(\.hudSpec) private var spec
    @ObservedObject var pm: PlaybackManager
    private let spring = Animation.spring(response: 0.52, dampingFraction: 0.86)
    private let browseSpring = Animation.spring(response: 0.42, dampingFraction: 0.86)

    var body: some View {
        let cur = pm.currentIndex
        let browsing = pm.isBrowsingLyrics
        let displayCenter = browsing ? pm.browseLinePosition : Double(cur)
        let centerIdx = browsing ? Int(pm.browseLinePosition.rounded()) : cur
        let lo = max(0, centerIdx - 3), hi = min(pm.lyrics.count - 1, centerIdx + 3)
        ZStack {
            if !browsing && (cur < 0 || (pm.lyrics.indices.contains(cur) && pm.lyrics[cur].text.isEmpty)) {
                BreathingDots(pm: pm, index: cur)
            }
            if lo <= hi {
                ForEach(lo...hi, id: \.self) { i in
                    LyricRow(
                        pm: pm,
                        index: i,
                        distance: Double(i) - displayCenter,
                        isBrowsing: browsing,
                        isLiveLine: i == cur
                    )
                    .offset(y: CGFloat(Double(i) - displayCenter) * spec.rowH)
                    .transition(.identity)
                }
            }
        }
        .animation(spring, value: cur)
        .animation(browseSpring, value: browsing)
        .frame(maxWidth: .infinity)
        .allowsHitTesting(browsing)
    }
}

struct LyricRow: View {
    @Environment(\.hudSpec) private var spec
    @ObservedObject var pm: PlaybackManager
    let index: Int
    let distance: Double
    let isBrowsing: Bool
    let isLiveLine: Bool
    @State private var isHovered = false

    var body: some View {
        if pm.lyrics.indices.contains(index) {
            let line = pm.lyrics[index]
            let absDist = abs(distance)
            let focus = max(0.0, 1.0 - absDist)
            let scale = 0.68 + 0.32 * focus
            let opacity = absDist <= 1.0
                ? (0.55 + 0.45 * focus)
                : max(0.18, 0.55 - 0.18 * (absDist - 1.0))
            let blurRadius = absDist > 1.0 ? min(2.5, (absDist - 1.0) * 2.5) : 0.0
            let karaokeActive = isBrowsing ? isLiveLine : (absDist < 0.5)

            if line.text.isEmpty {
                if isBrowsing {
                    HStack(spacing: 8) {
                        ForEach(0..<3, id: \.self) { _ in
                            Circle()
                                .fill(.white.opacity(0.42))
                                .frame(width: 8, height: 8)
                        }
                    }
                    .frame(width: spec.width - 56, height: spec.rowH)
                    .scaleEffect(scale)
                    .opacity(opacity)
                    .blur(radius: blurRadius)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        pm.seekToLyric(at: index)
                    }
                }
            } else {
                let charCount = line.text.count
                let adaptiveFont: CGFloat = charCount > 55
                    ? spec.font * 0.78
                    : (charCount > 36 ? spec.font * 0.88 : spec.font)

                Group {
                    if !line.syllables.isEmpty {
                        WordSyncedLyricView(
                            pm: pm,
                            line: line,
                            fontSize: adaptiveFont,
                            active: karaokeActive,
                            isBrowsePreview: isBrowsing && !isLiveLine
                        )
                    } else {
                        Text(line.text)
                            .foregroundStyle(.white.opacity(karaokeActive ? 0.38 : (isBrowsing ? 0.96 : 0.85)))
                            .font(.system(size: adaptiveFont, weight: .bold, design: .rounded))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .minimumScaleFactor(0.7)
                    }
                }
                .frame(width: spec.width - 56, height: spec.rowH)
                .background {
                    if isBrowsing {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(.white.opacity(isHovered ? 0.10 : 0))
                    }
                }
                .scaleEffect(scale)
                .opacity(opacity)
                .blur(radius: blurRadius)
                .contentShape(Rectangle())
                .onHover { hovering in
                    isHovered = hovering
                }
                .onTapGesture {
                    pm.seekToLyric(at: index)
                }
            }
        }
    }
}

// MARK: - Word-by-Word Karaoke Flow View

private struct WordCluster: Identifiable {
    let id: Int
    let syllables: [LyricSyllable]
}

struct WordSyncedLyricView: View {
    @ObservedObject var pm: PlaybackManager
    let line: LyricLine
    let fontSize: CGFloat
    let active: Bool
    var isBrowsePreview: Bool = false

    private var clusters: [WordCluster] {
        var out: [WordCluster] = []
        var buf: [LyricSyllable] = []
        for syl in line.syllables {
            buf.append(syl)
            if syl.text.last?.isWhitespace == true {
                out.append(WordCluster(id: out.count, syllables: buf))
                buf = []
            }
        }
        if !buf.isEmpty {
            out.append(WordCluster(id: out.count, syllables: buf))
        }
        return out
    }

    var body: some View {
        let grouped = clusters
        TimelineView(.animation(minimumInterval: nil, paused: !active)) { ctx in
            let now = active ? pm.lyricPosition(at: ctx.date) : (line.time - 1.0)
            CenteredWordFlowLayout(lineSpacing: 1) {
                ForEach(grouped) { cluster in
                    HStack(spacing: 0) {
                        ForEach(cluster.syllables) { syl in
                            syllableView(syl, now: now, active: active)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func syllableView(_ syl: LyricSyllable, now: TimeInterval, active: Bool) -> some View {
        let entryLead: TimeInterval = 0.04
        let dur = max(0.08, syl.end - syl.start + entryLead)
        let raw = active ? min(1.0, max(0.0, (now - (syl.start - entryLead)) / dur)) : 0.0
        // Blended smoothstep for liquid, continuous illumination across words.
        let smooth = raw * raw * (3.0 - 2.0 * raw)
        let eased = 0.45 * raw + 0.55 * smooth
        let floatProgress = min(1.0, raw * 1.4)
        let lift = raw > 0.0 ? (1.0 - pow(1.0 - floatProgress, 3.0)) * 1.6 : 0.0
        let glow = (raw > 0.0 && raw < 1.0) ? sin(raw * .pi) : 0.0
        let swell = dur >= 0.45 ? (1.0 + 0.025 * glow) : 1.0
        let weight: Font.Weight = syl.isBackground ? .semibold : .bold
        let size = syl.isBackground ? fontSize * 0.86 : fontSize
        let baseOpacity = active
            ? (syl.isBackground ? 0.24 : 0.34)
            : (isBrowsePreview
                ? (syl.isBackground ? 0.60 : 0.96)
                : (syl.isBackground ? 0.45 : 0.88))

        ZStack {
            Text(syl.text)
                .foregroundStyle(.white.opacity(baseOpacity))
            if active {
                Text(syl.text)
                    .foregroundStyle(.white.opacity(syl.isBackground ? 0.85 : 1.0))
                    .mask(KaraokeMask(fill: eased, feather: 0.42))
            }
        }
        .font(.system(size: size, weight: weight, design: .rounded))
        .fixedSize(horizontal: true, vertical: false)
        .scaleEffect(swell)
        .offset(y: -lift)
        .shadow(color: .white.opacity(0.36 * glow), radius: 5)
    }
}

/// Centered wrapping layout so multi-syllable words wrap as atomic units cleanly centered in the HUD.
struct CenteredWordFlowLayout: Layout {
    var lineSpacing: CGFloat = 1

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? 500
        let rows = arrangeRows(maxWidth: maxW, subviews: subviews)
        let totalH = rows.reduce(CGFloat(0)) { $0 + $1.height } + CGFloat(max(0, rows.count - 1)) * lineSpacing
        let maxRowW = rows.map(\.width).max() ?? 0
        return CGSize(width: min(maxW, maxRowW), height: totalH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrangeRows(maxWidth: bounds.width, subviews: subviews)
        let totalH = rows.reduce(CGFloat(0)) { $0 + $1.height } + CGFloat(max(0, rows.count - 1)) * lineSpacing
        var y = bounds.midY - totalH / 2

        for row in rows {
            var x = bounds.midX - row.width / 2
            for item in row.items {
                let pt = CGPoint(x: x, y: y + (row.height - item.size.height) / 2)
                item.subview.place(at: pt, proposal: ProposedViewSize(item.size))
                x += item.size.width
            }
            y += row.height + lineSpacing
        }
    }

    private struct RowItem {
        let subview: LayoutSubview
        let size: CGSize
    }

    private struct FlowRow {
        var items: [RowItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrangeRows(maxWidth: CGFloat, subviews: Subviews) -> [FlowRow] {
        var rows: [FlowRow] = []
        var current = FlowRow()

        for sub in subviews {
            let sz = sub.sizeThatFits(.unspecified)
            if !current.items.isEmpty && current.width + sz.width > maxWidth {
                rows.append(current)
                current = FlowRow()
            }
            current.items.append(RowItem(subview: sub, size: sz))
            current.width += sz.width
            current.height = max(current.height, sz.height)
        }
        if !current.items.isEmpty {
            rows.append(current)
        }
        return rows
    }
}

struct KaraokeMask: View {
    let fill: Double
    var feather: Double = 0.42

    @ViewBuilder
    var body: some View {
        if fill <= 0.0001 {
            Color.clear
        } else if fill >= 0.9999 {
            Color.white
        } else {
            let lead = min(1.0, max(0.0, fill * (1.0 + feather)))
            let trail = max(0.0, lead - feather)
            LinearGradient(
                stops: [
                    .init(color: .white, location: 0.0),
                    .init(color: .white, location: trail),
                    .init(color: .white.opacity(0), location: lead),
                    .init(color: .white.opacity(0), location: 1.0)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
    }
}

/// Instrumental break / long intro: three dots that fill until the next line.
struct BreathingDots: View {
    @Environment(\.hudSpec) private var spec
    @ObservedObject var pm: PlaybackManager
    let index: Int

    var body: some View {
        TimelineView(.animation) { ctx in
            let p = pm.lyricPosition(at: ctx.date)
            let start = pm.lyrics.indices.contains(index) ? pm.lyrics[index].time : 0
            let nextIdx = index + 1
            let end = pm.lyrics.indices.contains(nextIdx) ? pm.lyrics[nextIdx].time : start + 1
            let f = min(1, max(0, (p - start) / max(0.1, end - start)))
            let breath = 1 + 0.08 * sin(ctx.date.timeIntervalSinceReferenceDate * 3)
            HStack(spacing: 14) {
                ForEach(0..<3, id: \.self) { i in
                    let local = min(1, max(0, f * 3 - Double(i)))
                    Circle().fill(.white.opacity(0.25 + 0.75 * local))
                        .frame(width: 13, height: 13)
                        .scaleEffect((0.8 + 0.3 * local) * breath)
                }
            }
            .opacity(end - p < 0.35 ? max(0, (end - p) / 0.35) : 1)
        }
        .offset(y: index < 0 ? -spec.rowH * 0.2 : 0)
    }
}

/// A vertical, gently undulating liquid edge whose crest sits at `front`.
struct WaveEdge: Shape {
    var front: CGFloat
    var t: Double
    var amp: CGFloat
    var height: CGFloat
    var closed: Bool

    func path(in rect: CGRect) -> Path {
        func x(_ y: CGFloat) -> CGFloat {
            let n = y / max(height, 1)
            return front
                + amp * CGFloat(sin(Double(n) * .pi * 3 + t * 1.5))
                + amp * 0.45 * CGFloat(sin(Double(n) * .pi * 5.4 - t * 1.0))
        }
        var p = Path()
        if closed { p.move(to: CGPoint(x: -40, y: -10)); p.addLine(to: CGPoint(x: x(-10), y: -10)) }
        else { p.move(to: CGPoint(x: x(-10), y: -10)) }
        var y: CGFloat = -10
        while y <= height + 10 { y += 4; p.addLine(to: CGPoint(x: x(y), y: y)) }
        if closed { p.addLine(to: CGPoint(x: -40, y: height + 10)); p.closeSubpath() }
        return p
    }
}

// MARK: - Hover Bottom Controls

struct BottomControlsBar: View {
    @ObservedObject var pm: PlaybackManager
    @State private var isHovered = false

    var body: some View {
        ZStack {
            if isHovered && pm.track != nil {
                HStack(spacing: 14) {
                    Button(action: { pm.previousTrack() }) {
                        Image(systemName: "backward.fill")
                            .font(.system(size: 13, weight: .bold))
                            .frame(width: 36, height: 24)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Button(action: { pm.togglePlayPause() }) {
                        Image(systemName: pm.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 16, weight: .bold))
                            .frame(width: 36, height: 24)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Button(action: { pm.nextTrack() }) {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 13, weight: .bold))
                            .frame(width: 36, height: 24)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .foregroundStyle(.white)
                .transition(.asymmetric(insertion: .opacity.combined(with: .scale(scale: 0.9)),
                                        removal: .opacity.combined(with: .scale(scale: 0.9))))
            } else if let t = pm.track {
                HStack(spacing: 6) {
                    if let badge = t.source.badgeLabel {
                        HStack(spacing: 3) {
                            Image(systemName: t.source.sfSymbol)
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(badge)
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                        .foregroundStyle(.white.opacity(0.88))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(.white.opacity(0.14)))
                    }
                    Text("\(t.title) — \(t.artist)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .transition(.opacity)
            } else {
                Text("")
                    .font(.system(size: 11))
            }
        }
        .frame(height: 24)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                isHovered = hovering
            }
        }
    }
}
