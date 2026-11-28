import AppKit
import Foundation

final class VolumeMonitor {
    enum Event {
        case mounted(URL?)
        case unmounted(URL?)
    }

    private var tokens: [NSObjectProtocol] = []

    func start(onChange: @escaping (Event) -> Void) {
        stop()
        let center = NSWorkspace.shared.notificationCenter
        tokens = [
            center.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { note in
                onChange(.mounted(note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL))
            },
            center.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { note in
                onChange(.unmounted(note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL))
            },
        ]
    }

    func stop() {
        let center = NSWorkspace.shared.notificationCenter
        tokens.forEach { center.removeObserver($0) }
        tokens.removeAll()
    }
}
