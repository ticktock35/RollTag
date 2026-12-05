import AppKit
import SwiftUI

enum WaveformPalette {
    /// DaVinci-style green. The scrub bar always sits on dark chrome, so one value serves both appearances.
    static let played = Color(red: 0.11, green: 0.80, blue: 0.40)
    static let unplayed = Color(red: 0.11, green: 0.80, blue: 0.40).opacity(0.36)
    static let placeholder = Color.white.opacity(0.14)
    static let playhead = Color.white
}

/// Where an AppKit slider's knob centre sits at the minimum and maximum value. SwiftUI's `Slider` maps its
/// value to the knob centre, not the bar's edges, so the waveform is inset by the same amounts.
@MainActor
enum SliderTrackMetrics {
    private static var cache: [Int: (leading: CGFloat, trailing: CGFloat)] = [:]

    static func knobInsets(_ size: NSControl.ControlSize) -> (leading: CGFloat, trailing: CGFloat) {
        if let hit = cache[Int(size.rawValue)] { return hit }
        let width: CGFloat = 300
        let slider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
        slider.controlSize = size
        slider.frame = NSRect(x: 0, y: 0, width: width, height: 24)
        var result: (leading: CGFloat, trailing: CGFloat) = (8, 8)
        if let cell = slider.cell as? NSSliderCell {
            slider.doubleValue = 0
            let low = cell.knobRect(flipped: slider.isFlipped).midX
            slider.doubleValue = 1
            let high = cell.knobRect(flipped: slider.isFlipped).midX
            let trailing = width - high
            if low >= 0, low < 30, trailing >= 0, trailing < 30 {
                result = (low, trailing)
            }
        }
        cache[Int(size.rawValue)] = result
        return result
    }
}

/// Mirrored peak polygon, drawn once per size; equal inputs skip the redraw while the playhead moves.
private struct WaveformPeaksCanvas: View, Equatable {
    let waveform: AudioWaveform
    let color: Color

    var body: some View {
        Canvas { context, size in
            context.fill(Self.path(for: waveform, in: size), with: .color(color))
        }
    }

    static func path(for waveform: AudioWaveform, in size: CGSize) -> Path {
        let columns = max(Int(size.width.rounded(.down)), 1)
        let count = waveform.binCount
        let mid = size.height / 2
        let half = max(size.height / 2 - 0.5, 0)
        guard count > 0, size.width > 0 else { return Path() }
        var amplitudes = [CGFloat](repeating: 0, count: columns)
        for column in 0..<columns {
            let lower = column * count / columns
            let upper = max((column + 1) * count / columns, lower + 1)
            var peak: UInt8 = 0
            for bin in lower..<min(upper, count) where waveform.peaks[bin] > peak {
                peak = waveform.peaks[bin]
            }
            // Never thinner than half a point, so silence still reads as a line.
            amplitudes[column] = max(CGFloat(peak) / 255 * half, 0.5)
        }
        let step = size.width / CGFloat(columns)
        var path = Path()
        path.move(to: CGPoint(x: 0, y: mid - amplitudes[0]))
        for column in 0..<columns {
            path.addLine(to: CGPoint(x: CGFloat(column) * step, y: mid - amplitudes[column]))
            path.addLine(to: CGPoint(x: CGFloat(column + 1) * step, y: mid - amplitudes[column]))
        }
        for column in stride(from: columns - 1, through: 0, by: -1) {
            path.addLine(to: CGPoint(x: CGFloat(column + 1) * step, y: mid + amplitudes[column]))
            path.addLine(to: CGPoint(x: CGFloat(column) * step, y: mid + amplitudes[column]))
        }
        path.closeSubpath()
        return path
    }
}

/// Begin/end bookkeeping for a scrub drag, so `onScrubEnded` runs exactly once per drag even when the strip
/// disappears or stops accepting drags mid-way.
struct WaveformScrubTracker: Equatable {
    private(set) var isActive = false

    /// A drag moved. True when this is its first move (call `onScrubBegan`).
    mutating func moved() -> Bool {
        guard !isActive else { return false }
        isActive = true
        return true
    }

    /// The drag ended, was cancelled, the strip went away, or scrubbing was switched off.
    /// True when a drag was active (call `onScrubEnded`).
    mutating func stop() -> Bool {
        guard isActive else { return false }
        isActive = false
        return true
    }

    /// Same rule as the slider: no scrubbing before the duration is known.
    static func acceptsScrub(hasHandler: Bool, isEnabled: Bool) -> Bool {
        hasHandler && isEnabled
    }
}

/// The waveform strip shared by every scrub bar and the trim editor.
struct AudioWaveformStrip: View {
    var waveform: AudioWaveform?
    /// Part drawn bright, as fractions of the duration (0…played for the player, the trim range in the editor).
    var brightRange: ClosedRange<Double>
    /// Playhead position as a fraction, or nil for none.
    var playhead: Double?
    /// Duration the scrub bar spans. When it differs from the waveform's own, the bins are stretched to match.
    var timelineDuration: Double = 0
    var leadingInset: CGFloat = 0
    var trailingInset: CGFloat = 0
    /// Off while the duration is unknown, like the slider's `.disabled`.
    var isScrubEnabled = true
    var onScrubBegan: (() -> Void)?
    var onScrub: ((Double) -> Void)?
    var onScrubEnded: (() -> Void)?

    @State private var scrub = WaveformScrubTracker()

    private var acceptsScrub: Bool {
        WaveformScrubTracker.acceptsScrub(hasHandler: onScrub != nil, isEnabled: isScrubEnabled)
    }

    var body: some View {
        GeometryReader { geo in
            let track = max(geo.size.width - leadingInset - trailingInset, 1)
            let height = geo.size.height
            ZStack(alignment: .topLeading) {
                if let waveform {
                    let span = track * CGFloat(spanRatio(waveform))
                    WaveformPeaksCanvas(waveform: waveform, color: WaveformPalette.unplayed)
                        .equatable()
                        .frame(width: span, height: height)
                    WaveformPeaksCanvas(waveform: waveform, color: WaveformPalette.played)
                        .equatable()
                        .frame(width: span, height: height)
                        .mask(alignment: .topLeading) {
                            let lower = clamp(brightRange.lowerBound)
                            let upper = clamp(brightRange.upperBound)
                            Rectangle()
                                .frame(width: max(CGFloat(upper - lower) * track, 0), height: height)
                                .offset(x: CGFloat(lower) * track)
                        }
                } else {
                    Rectangle()
                        .fill(WaveformPalette.placeholder)
                        .frame(width: track, height: 1)
                        .offset(y: height / 2 - 0.5)
                }
            }
            .frame(width: track, height: height, alignment: .topLeading)
            .clipped()
            .offset(x: leadingInset)
            .overlay(alignment: .topLeading) {
                if let playhead, waveform != nil {
                    Rectangle()
                        .fill(WaveformPalette.playhead)
                        .frame(width: 1.5, height: height)
                        .offset(x: leadingInset + CGFloat(clamp(playhead)) * track - 0.75)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .gesture(scrubGesture(track: track), including: acceptsScrub ? .all : .none)
        }
        .accessibilityHidden(true)
        .onChange(of: acceptsScrub) { _, accepts in
            if !accepts { stopScrub() }
        }
        .onDisappear { stopScrub() }
    }

    private func stopScrub() {
        if scrub.stop() { onScrubEnded?() }
    }

    private func scrubGesture(track: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard acceptsScrub else { return }
                if scrub.moved() { onScrubBegan?() }
                onScrub?(clamp(Double((value.location.x - leadingInset) / track)))
            }
            .onEnded { _ in stopScrub() }
    }

    private func spanRatio(_ waveform: AudioWaveform) -> Double {
        guard timelineDuration > 0, waveform.duration > 0 else { return 1 }
        return min(max(waveform.duration / timelineDuration, 0.01), 4)
    }

    private func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }
}

extension VerticalAlignment {
    private enum ScrubBarCenter: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat {
            context[VerticalAlignment.center]
        }
    }

    /// Time labels line up with the slider, not with the slider plus the waveform above it.
    static let scrubBarCenter = VerticalAlignment(ScrubBarCenter.self)
}

/// current time | slider (flexible) | duration, with the optional waveform stacked in the slider's own
/// column so both get exactly the same x-range.
struct ScrubTimelineRow<Waveform: View, Bar: View>: View {
    var leading: String
    var trailing: String
    var showsWaveform: Bool
    var spacing: CGFloat = 2
    @ViewBuilder var waveform: () -> Waveform
    @ViewBuilder var bar: () -> Bar

    var body: some View {
        HStack(alignment: .scrubBarCenter, spacing: 8) {
            label(leading, alignment: .leading)
            VStack(spacing: spacing) {
                if showsWaveform {
                    waveform()
                        .frame(maxWidth: .infinity)
                }
                bar()
                    .frame(maxWidth: .infinity)
                    .alignmentGuide(.scrubBarCenter) { $0[VerticalAlignment.center] }
            }
            .frame(maxWidth: .infinity)
            label(trailing, alignment: .trailing)
        }
        .frame(maxWidth: .infinity)
    }

    private func label(_ text: String, alignment: Alignment) -> some View {
        Text(text)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.9))
            .frame(minWidth: 44, alignment: alignment)
            .fixedSize()
    }
}
