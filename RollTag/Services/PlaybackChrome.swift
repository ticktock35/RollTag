import AppKit
import Foundation
import Observation

/// When the player's control bar is shown. Shared by the player pane (main window and second screen) and
/// fullscreen, so both fade out after the same delay.
enum PlaybackChromePolicy {
    /// Seconds without activity before the bar fades out.
    static let hideDelay: TimeInterval = 2.5

    /// - Parameters:
    ///   - hidesWhilePaused: fullscreen keeps its old rule of hiding even when paused; the pane never does.
    static func isVisible(
        isPlaying: Bool,
        isScrubbing: Bool,
        secondsSinceLastInteraction: TimeInterval,
        menuOpen: Bool,
        hoveringControls: Bool = false,
        hidesWhilePaused: Bool = false
    ) -> Bool {
        if isScrubbing || menuOpen || hoveringControls { return true }
        if !isPlaying, !hidesWhilePaused { return true }
        return secondsSinceLastInteraction < hideDelay
    }
}

/// Counts open menus (context menus, menu bar, pop-up buttons) so the bar never fades under one.
@MainActor
@Observable
final class MenuTrackingMonitor {
    static let shared = MenuTrackingMonitor()

    private(set) var openCount = 0
    var isOpen: Bool { openCount > 0 }
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MenuTrackingMonitor.shared.openCount += 1 }
        })
        observers.append(center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let monitor = MenuTrackingMonitor.shared
                monitor.openCount = max(monitor.openCount - 1, 0)
            }
        })
    }
}

/// Live state for one control bar: feeds `PlaybackChromePolicy` and re-checks it when the delay runs out.
@MainActor
@Observable
final class PlaybackChromeVisibility {
    private(set) var isVisible = true

    @ObservationIgnored let hidesWhilePaused: Bool
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var lastInteraction: Date
    @ObservationIgnored private var hoveringControls = false
    @ObservationIgnored private var isPlaying = false
    @ObservationIgnored private var isScrubbing = false
    @ObservationIgnored private var menuOpen = false
    @ObservationIgnored private var timer: Task<Void, Never>?

    init(hidesWhilePaused: Bool = false, now: @escaping () -> Date = Date.init) {
        self.hidesWhilePaused = hidesWhilePaused
        self.now = now
        lastInteraction = now()
    }

    /// Mouse moved over the player, a click, a playback shortcut, a new clip.
    func noteInteraction() {
        lastInteraction = now()
        // Mouse moves arrive many times a second: a pending check already re-reads the new time.
        if isVisible, timer != nil { return }
        evaluate()
    }

    func setHoveringControls(_ hovering: Bool) {
        guard hovering != hoveringControls else { return }
        hoveringControls = hovering
        // Leaving the bar starts a fresh countdown rather than hiding at once.
        lastInteraction = now()
        evaluate()
    }

    func update(isPlaying: Bool, isScrubbing: Bool, menuOpen: Bool) {
        // Any change (play/pause, a scrub starting or ending, a menu opening or closing) restarts the countdown.
        let changed = isPlaying != self.isPlaying || isScrubbing != self.isScrubbing || menuOpen != self.menuOpen
        self.isPlaying = isPlaying
        self.isScrubbing = isScrubbing
        self.menuOpen = menuOpen
        if changed {
            lastInteraction = now()
        }
        evaluate()
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    func evaluate() {
        let elapsed = now().timeIntervalSince(lastInteraction)
        let visible = PlaybackChromePolicy.isVisible(
            isPlaying: isPlaying,
            isScrubbing: isScrubbing,
            secondsSinceLastInteraction: elapsed,
            menuOpen: menuOpen,
            hoveringControls: hoveringControls,
            hidesWhilePaused: hidesWhilePaused
        )
        if visible != isVisible {
            isVisible = visible
        }
        timer?.cancel()
        timer = nil
        let remaining = PlaybackChromePolicy.hideDelay - elapsed
        guard visible, remaining > 0 else { return }
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(remaining + 0.05))
            guard !Task.isCancelled else { return }
            self?.evaluate()
        }
    }
}
