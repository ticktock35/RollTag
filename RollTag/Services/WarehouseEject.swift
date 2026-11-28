import AppKit
import Foundation

/// The volume a warehouse root sits on, as seen when the warehouse was last online.
struct WarehouseVolume: Equatable, Hashable {
    var key: VolumeKey
    var name: String
    var canEject: Bool
}

/// Identifies a mounted volume: its UUID when the file system has one, otherwise its mount path.
struct VolumeKey: Equatable, Hashable {
    var path: String
    var uuid: String?

    init(path: String, uuid: String? = nil) {
        self.path = URL(fileURLWithPath: path).standardizedFileURL.path
        self.uuid = uuid
    }

    func matches(_ other: VolumeKey) -> Bool {
        if let uuid, let otherUUID = other.uuid { return uuid == otherUUID }
        return path == other.path
    }
}

/// The resource values that decide whether a volume gets an eject button.
struct VolumeResourceFlags: Equatable {
    var volumePath: String
    var isEjectable: Bool?
    var isRemovable: Bool?
    var isInternal: Bool?
    var isRootFileSystem: Bool?
    var isLocal: Bool?
}

struct EjectCandidate: Equatable {
    var id: UUID
    var name: String
    var isOnline: Bool
    var volume: VolumeKey?
}

/// A warehouse the user released with ⏏. It comes back on a mount of its volume only after that volume was
/// seen unmounted while released (sleep / wake or Time Machine style mounts without an unmount don't count).
struct ReleasedWarehouse: Equatable {
    var volume: VolumeKey
    var sawUnmount = false
}

/// Why an itinerary of an offline warehouse can't be opened, renamed or deleted.
enum ItineraryUnavailableReason: Equatable {
    /// ⏏ in RollTag; the disk is still plugged in. 「重新連上」 brings it back.
    case releasedInRollTag
    /// The disk is really unplugged (or the folder is gone).
    case disconnected

    var openRefusedKey: String {
        self == .releasedInRollTag ? "itinerary.released.openRefused" : "itinerary.offline.openRefused"
    }

    var menuKey: String {
        self == .releasedInRollTag ? "itinerary.released.menu" : "itinerary.offline.menu"
    }

    var editRefusedKey: String {
        self == .releasedInRollTag ? "itinerary.released.editRefused" : "itinerary.offline.editRefused"
    }

    var deleteRefusedKey: String {
        self == .releasedInRollTag ? "itinerary.released.deleteRefused" : "itinerary.offline.deleteRefused"
    }
}

enum EjectAIBlock: Equatable {
    case running
    case pendingConfirmation
}

/// What the status line says after a warehouse is ejected in RollTag.
enum EjectResult: Equatable {
    /// Nothing else on that disk is in use: the SSD can be ejected in Finder.
    case safeToEjectInFinder
    /// Other warehouses on the same volume are still online.
    case siblingsStillOnline([String])
}

/// ⏏ only makes RollTag let go of one warehouse; it never unmounts the disk. Unplugging is done in Finder.
enum WarehouseEject {
    /// The boot volume and the system's own volumes never get an eject button.
    static func canEject(_ flags: VolumeResourceFlags) -> Bool {
        let path = flags.volumePath
        if flags.isRootFileSystem == true { return false }
        if path == "/" || path.isEmpty || path.hasPrefix("/System/Volumes") { return false }
        if flags.isEjectable == true || flags.isRemovable == true { return true }
        if flags.isInternal == false { return true }
        if flags.isLocal == false { return true }
        return false
    }

    /// Other online warehouses on the same volume as `target`. They stay online when `target` is ejected.
    static func onlineSiblings(of target: UUID, candidates: [EjectCandidate]) -> [EjectCandidate] {
        guard let volume = candidates.first(where: { $0.id == target })?.volume else { return [] }
        return candidates.filter { candidate in
            guard candidate.id != target, candidate.isOnline, let other = candidate.volume else { return false }
            return other.matches(volume)
        }
    }

    static func result(target: UUID, candidates: [EjectCandidate]) -> EjectResult {
        let siblings = onlineSiblings(of: target, candidates: candidates)
        return siblings.isEmpty ? .safeToEjectInFinder : .siblingsStillOnline(siblings.map(\.name))
    }

    /// Online in RollTag: the folder is there and the user has not ejected it (and no eject is under way).
    static func isAvailable(_ id: UUID, folderExists: Bool, ejected: Set<UUID>) -> Bool {
        folderExists && !ejected.contains(id)
    }

    /// Released warehouses that come back because their volume mounted again after being seen unmounted.
    /// A mount of another volume, one whose URL is unknown, or a remount with no unmount seen brings nothing back.
    static func reconnectedByMount(_ mounted: VolumeKey?, released: [UUID: ReleasedWarehouse]) -> Set<UUID> {
        guard let mounted else { return [] }
        return Set(released.filter { $0.value.sawUnmount && $0.value.volume.matches(mounted) }.keys)
    }

    /// Marks released warehouses whose volume just unmounted (by notification, or because their folder is gone).
    static func markingUnmounted(
        _ released: [UUID: ReleasedWarehouse],
        unmounted: VolumeKey?,
        folderGone: Set<UUID> = []
    ) -> [UUID: ReleasedWarehouse] {
        var next = released
        for (id, entry) in released {
            let volumeWentAway = unmounted.map { entry.volume.matches($0) } ?? false
            if volumeWentAway || folderGone.contains(id) {
                next[id]?.sawUnmount = true
            }
        }
        return next
    }

    static func itineraryUnavailableReason(releasedInRollTag: Bool) -> ItineraryUnavailableReason {
        releasedInRollTag ? .releasedInRollTag : .disconnected
    }

    /// The warehouse a sidebar row belongs to, if any.
    static func warehouseID(of selection: SidebarSelection) -> UUID? {
        switch selection {
        case .warehouse(let id), .warehouseFolder(let id, _), .gpx(let id, _), .itinerary(let id, _):
            return id
        case .collection, .tagCategory:
            return nil
        }
    }

    /// Where the sidebar goes when the selected row's warehouse is ejected. nil keeps the current selection.
    static func fallbackSelection(_ selection: SidebarSelection, ejected: Set<UUID>) -> SidebarSelection? {
        guard let id = warehouseID(of: selection), ejected.contains(id) else { return nil }
        return .collection(.all)
    }

    /// Whether a file (player media, trim source) lives inside a folder (the ejected warehouse root).
    static func isURL(_ url: URL, inside folder: URL) -> Bool {
        let root = folder.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard root != "/" else { return false }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return path == root || path.hasPrefix(prefix)
    }

    /// 「A」、「B」 / “A”, “B”
    static func quotedNames(_ names: [String], quote: String, separator: String) -> String {
        names.map { String(format: quote, $0) }.joined(separator: separator)
    }

    /// One scan per warehouse at a time; none while it is unavailable or an eject asked scans to stop.
    static func shouldStartReconcile(_ id: UUID, isAvailable: Bool, aborted: Bool, running: Set<UUID>) -> Bool {
        isAvailable && !aborted && !running.contains(id)
    }

    /// Why an eject must wait for AI tagging. AI work only on other warehouses never blocks it.
    static func aiBlock(
        ejected: Set<UUID>,
        runningWarehouseIDs: [UUID],
        pendingWarehouseIDs: [UUID],
        pendingConfirmation: Bool
    ) -> EjectAIBlock? {
        if runningWarehouseIDs.contains(where: ejected.contains) { return .running }
        if pendingConfirmation, pendingWarehouseIDs.contains(where: ejected.contains) { return .pendingConfirmation }
        return nil
    }

    /// ⌘E typed while a text field or text view has focus is not an eject. Choosing the menu item with the mouse
    /// still works.
    static func ignoresMenuEject(isKeyEquivalent: Bool, firstResponder: NSResponder?) -> Bool {
        isKeyEquivalent && firstResponder is NSText
    }

    // MARK: - Live system

    static func resourceFlags(for url: URL) -> (flags: VolumeResourceFlags, key: VolumeKey, name: String)? {
        let keys: Set<URLResourceKey> = [
            .volumeURLKey, .volumeNameKey, .volumeLocalizedNameKey, .volumeIsEjectableKey, .volumeUUIDStringKey,
            .volumeIsRemovableKey, .volumeIsInternalKey, .volumeIsRootFileSystemKey, .volumeIsLocalKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys), let volumeURL = values.volume else { return nil }
        let flags = VolumeResourceFlags(
            volumePath: volumeURL.standardizedFileURL.path,
            isEjectable: values.volumeIsEjectable,
            isRemovable: values.volumeIsRemovable,
            isInternal: values.volumeIsInternal,
            isRootFileSystem: values.volumeIsRootFileSystem,
            isLocal: values.volumeIsLocal
        )
        let name = values.volumeLocalizedName ?? values.volumeName ?? volumeURL.lastPathComponent
        return (flags, VolumeKey(path: volumeURL.path, uuid: values.volumeUUIDString), name)
    }

    static func volume(for url: URL) -> WarehouseVolume? {
        guard let info = resourceFlags(for: url) else { return nil }
        return WarehouseVolume(key: info.key, name: info.name, canEject: canEject(info.flags))
    }

    /// Key of a volume that just mounted (from the mount notification's URL).
    static func volumeKey(forMounted url: URL?) -> VolumeKey? {
        guard let url else { return nil }
        let uuid = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
        return VolumeKey(path: url.path, uuid: uuid)
    }
}

/// Warehouse roots RollTag has released (⏏). Thumbnail work that was already in flight must not write into
/// their `.rolltag/thumbs` (or recreate the folder) after the release.
final class ThumbnailWriteGate: @unchecked Sendable {
    static let shared = ThumbnailWriteGate()

    private let lock = NSLock()
    private var blockedRoots: Set<String> = []

    func block(root: URL) {
        lock.lock()
        blockedRoots.insert(root.standardizedFileURL.path)
        lock.unlock()
    }

    func unblock(root: URL) {
        lock.lock()
        blockedRoots.remove(root.standardizedFileURL.path)
        lock.unlock()
    }

    func allowsWrite(to url: URL) -> Bool {
        lock.lock()
        let roots = blockedRoots
        lock.unlock()
        return !roots.contains { WarehouseEject.isURL(url, inside: URL(fileURLWithPath: $0)) }
    }
}

/// Warehouses being ejected. Scan / hash / analysis loops on background threads read it to stop early.
final class WarehouseAbortFlags: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<UUID> = []

    func insert(_ values: [UUID]) {
        lock.lock()
        ids.formUnion(values)
        lock.unlock()
    }

    func remove(_ values: [UUID]) {
        lock.lock()
        ids.subtract(values)
        lock.unlock()
    }

    func contains(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return ids.contains(id)
    }

    var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ids.isEmpty
    }
}
