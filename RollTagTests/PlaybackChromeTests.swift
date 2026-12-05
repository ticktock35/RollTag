import AppKit
import SwiftUI
import XCTest
@testable import RollTag

final class PlaybackChromeTests: XCTestCase {
    // MARK: Policy

    func testDelayIsFiveSeconds() {
        XCTAssertEqual(PlaybackChromePolicy.hideDelay, 2.5)
    }

    func testHidesOnlyWhilePlayingUntouched() {
        func visible(playing: Bool = true, scrubbing: Bool = false, idle: TimeInterval, menu: Bool = false, hover: Bool = false) -> Bool {
            PlaybackChromePolicy.isVisible(
                isPlaying: playing,
                isScrubbing: scrubbing,
                secondsSinceLastInteraction: idle,
                menuOpen: menu,
                hoveringControls: hover
            )
        }
        XCTAssertTrue(visible(idle: 2.4))
        XCTAssertFalse(visible(idle: 2.5))
        XCTAssertTrue(visible(playing: false, idle: 60), "never hides while paused")
        XCTAssertTrue(visible(scrubbing: true, idle: 60), "never hides while scrubbing")
        XCTAssertTrue(visible(idle: 60, menu: true), "never hides under a menu")
        XCTAssertTrue(visible(idle: 60, hover: true), "never hides under the pointer")
    }

    func testFullscreenKeepsHidingWhilePaused() {
        XCTAssertFalse(PlaybackChromePolicy.isVisible(
            isPlaying: false, isScrubbing: false, secondsSinceLastInteraction: 6, menuOpen: false, hidesWhilePaused: true
        ))
        XCTAssertTrue(PlaybackChromePolicy.isVisible(
            isPlaying: false, isScrubbing: true, secondsSinceLastInteraction: 6, menuOpen: false, hidesWhilePaused: true
        ))
    }

    // MARK: Live state with a fake clock

    @MainActor
    func testVisibilityFollowsActivity() {
        var clock = Date(timeIntervalSince1970: 1000)
        let chrome = PlaybackChromeVisibility(now: { clock })
        chrome.update(isPlaying: true, isScrubbing: false, menuOpen: false)
        XCTAssertTrue(chrome.isVisible)

        clock += 6
        chrome.evaluate()
        XCTAssertFalse(chrome.isVisible, "playing, untouched for 6 s")

        chrome.noteInteraction()
        XCTAssertTrue(chrome.isVisible, "mouse move, click or shortcut brings it back")

        clock += 6
        chrome.evaluate()
        XCTAssertFalse(chrome.isVisible)
        chrome.update(isPlaying: false, isScrubbing: false, menuOpen: false)
        XCTAssertTrue(chrome.isVisible, "pausing or reaching the end shows it")

        chrome.update(isPlaying: true, isScrubbing: true, menuOpen: false)
        clock += 30
        chrome.evaluate()
        XCTAssertTrue(chrome.isVisible, "a long scrub keeps it")
        chrome.update(isPlaying: true, isScrubbing: false, menuOpen: false)
        XCTAssertTrue(chrome.isVisible, "the countdown restarts when the scrub ends")

        chrome.setHoveringControls(true)
        clock += 30
        chrome.evaluate()
        XCTAssertTrue(chrome.isVisible, "hovering the bar keeps it")
        chrome.setHoveringControls(false)
        XCTAssertTrue(chrome.isVisible)
        clock += 5
        chrome.evaluate()
        XCTAssertFalse(chrome.isVisible)
        chrome.stop()
    }

    // MARK: Timeline layout

    /// The slider and the waveform share one column that fills the bar, at the pane's and fullscreen widths.
    @MainActor
    func testTimelineFillsWidthAndWaveformMatchesSlider() throws {
        for width: CGFloat in [600, 1245] {
            let row = ScrubTimelineRow(leading: "00:00", trailing: "00:08", showsWaveform: true) {
                FrameProbe().frame(height: 28)
            } bar: {
                Slider(value: .constant(0.5), in: 0...1).controlSize(.small)
            }
            .frame(width: width)
            let host = NSHostingView(rootView: row)
            host.frame = NSRect(x: 0, y: 0, width: width, height: 60)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()

            let slider = try XCTUnwrap(Self.find(NSSlider.self, in: host))
            let probe = try XCTUnwrap(Self.find(FrameProbeView.self, in: host))
            let sliderFrame = slider.convert(slider.bounds, to: host)
            let probeFrame = probe.convert(probe.bounds, to: host)
            XCTAssertGreaterThan(sliderFrame.width, width * 0.7, "slider fills the bar at \(width)")
            XCTAssertEqual(probeFrame.minX, sliderFrame.minX, accuracy: 1, "waveform starts with the slider at \(width)")
            XCTAssertEqual(probeFrame.maxX, sliderFrame.maxX, accuracy: 1, "waveform ends with the slider at \(width)")
            XCTAssertFalse(probeFrame.intersects(sliderFrame.insetBy(dx: 0, dy: 1)), "waveform and slider do not overlap")
        }
    }

    @MainActor
    func testRowWithoutWaveformStillFillsWidth() throws {
        let width: CGFloat = 900
        let row = ScrubTimelineRow(leading: "00:00", trailing: "1:02:03", showsWaveform: false) {
            EmptyView()
        } bar: {
            Slider(value: .constant(0), in: 0...1).controlSize(.small)
        }
        .frame(width: width)
        let host = NSHostingView(rootView: row)
        host.frame = NSRect(x: 0, y: 0, width: width, height: 30)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let slider = try XCTUnwrap(Self.find(NSSlider.self, in: host))
        XCTAssertGreaterThan(slider.convert(slider.bounds, to: host).width, width * 0.7)
    }

    @MainActor
    private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for sub in view.subviews {
            if let found = find(type, in: sub) { return found }
        }
        return nil
    }
}

private final class FrameProbeView: NSView {}

private struct FrameProbe: NSViewRepresentable {
    func makeNSView(context: Context) -> FrameProbeView { FrameProbeView() }
    func updateNSView(_ nsView: FrameProbeView, context: Context) {}
}
