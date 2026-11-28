import AppKit
import XCTest
@testable import RollTag

final class WarehouseEjectTests: XCTestCase {
    private let hokkaido = UUID()
    private let jinguashi = UUID()
    private let internalDrive = UUID()
    private let otherSSD = UUID()

    private func flags(
        _ path: String,
        ejectable: Bool? = false,
        removable: Bool? = false,
        onInternal: Bool? = true,
        root: Bool? = false,
        local: Bool? = true
    ) -> VolumeResourceFlags {
        VolumeResourceFlags(
            volumePath: path,
            isEjectable: ejectable,
            isRemovable: removable,
            isInternal: onInternal,
            isRootFileSystem: root,
            isLocal: local
        )
    }

    private func volume(_ name: String, uuid: String? = nil) -> VolumeKey {
        VolumeKey(path: "/Volumes/\(name)", uuid: uuid)
    }

    /// DavinciSSD holds 2026北海道之旅 and 1101金瓜石; T7 holds 舊素材; one warehouse is on the boot disk.
    private var candidates: [EjectCandidate] {
        [
            EjectCandidate(id: hokkaido, name: "2026北海道之旅", isOnline: true, volume: volume("DavinciSSD", uuid: "A1")),
            EjectCandidate(id: internalDrive, name: "家裡", isOnline: true, volume: VolumeKey(path: "/", uuid: "BOOT")),
            EjectCandidate(id: jinguashi, name: "1101金瓜石", isOnline: true, volume: volume("DavinciSSD", uuid: "A1")),
            EjectCandidate(id: otherSSD, name: "舊素材", isOnline: true, volume: volume("T7", uuid: "B2")),
        ]
    }

    func testBootVolumeNeverEjects() {
        XCTAssertFalse(WarehouseEject.canEject(flags("/", ejectable: true, onInternal: false, root: true)))
        XCTAssertFalse(WarehouseEject.canEject(flags("/", root: nil)))
        XCTAssertFalse(WarehouseEject.canEject(flags("/System/Volumes/Data", onInternal: false)))
    }

    func testExternalAndRemovableVolumesEject() {
        XCTAssertTrue(WarehouseEject.canEject(flags("/Volumes/DavinciSSD", ejectable: true, onInternal: false)))
        XCTAssertTrue(WarehouseEject.canEject(flags("/Volumes/T7", ejectable: false, onInternal: false)))
        XCTAssertTrue(WarehouseEject.canEject(flags("/Volumes/SD", removable: true, onInternal: true)))
        XCTAssertTrue(WarehouseEject.canEject(flags("/Volumes/NAS", ejectable: nil, removable: nil, onInternal: nil, local: false)))
    }

    func testInternalSecondVolumeDoesNotEject() {
        XCTAssertFalse(WarehouseEject.canEject(flags("/Volumes/Scratch")))
        XCTAssertFalse(WarehouseEject.canEject(flags("/Volumes/Scratch", ejectable: nil, removable: nil, onInternal: nil, local: nil)))
    }

    func testSelectionInsideEjectedWarehouseFallsBackToAll() {
        let ejected: Set<UUID> = [hokkaido, jinguashi]
        XCTAssertEqual(WarehouseEject.fallbackSelection(.warehouse(hokkaido), ejected: ejected), .collection(.all))
        XCTAssertEqual(WarehouseEject.fallbackSelection(.warehouseFolder(jinguashi, "DCIM/100"), ejected: ejected), .collection(.all))
        XCTAssertEqual(WarehouseEject.fallbackSelection(.gpx(hokkaido, "day1.gpx"), ejected: ejected), .collection(.all))
        XCTAssertEqual(WarehouseEject.fallbackSelection(.itinerary(hokkaido, UUID()), ejected: ejected), .collection(.all))
    }

    func testSelectionOutsideEjectedWarehouseStays() {
        let ejected: Set<UUID> = [hokkaido]
        XCTAssertNil(WarehouseEject.fallbackSelection(.warehouse(otherSSD), ejected: ejected))
        XCTAssertNil(WarehouseEject.fallbackSelection(.collection(.tagged), ejected: ejected))
        XCTAssertNil(WarehouseEject.fallbackSelection(.tagCategory("place"), ejected: ejected))
    }

    func testWarehouseOfSelection() {
        XCTAssertEqual(WarehouseEject.warehouseID(of: .warehouseFolder(hokkaido, "A")), hokkaido)
        XCTAssertNil(WarehouseEject.warehouseID(of: .collection(.all)))
    }

    func testQuotedNames() {
        XCTAssertEqual(WarehouseEject.quotedNames(["A", "B"], quote: "「%@」", separator: "、"), "「A」、「B」")
        XCTAssertEqual(WarehouseEject.quotedNames(["A", "B"], quote: "“%@”", separator: ", "), "“A”, “B”")
    }

    func testAIBlocksOnlyForClipsOnTheEjectedDisk() {
        let ejected: Set<UUID> = [hokkaido, jinguashi]
        XCTAssertEqual(
            WarehouseEject.aiBlock(ejected: ejected, runningWarehouseIDs: [otherSSD, hokkaido], pendingWarehouseIDs: [], pendingConfirmation: false),
            .running
        )
        XCTAssertEqual(
            WarehouseEject.aiBlock(ejected: ejected, runningWarehouseIDs: [], pendingWarehouseIDs: [jinguashi], pendingConfirmation: true),
            .pendingConfirmation
        )
        XCTAssertNil(WarehouseEject.aiBlock(ejected: ejected, runningWarehouseIDs: [otherSSD], pendingWarehouseIDs: [otherSSD], pendingConfirmation: true))
        XCTAssertNil(WarehouseEject.aiBlock(ejected: ejected, runningWarehouseIDs: [], pendingWarehouseIDs: [hokkaido], pendingConfirmation: false))
    }

    @MainActor
    func testCommandEIgnoredWhileTyping() {
        XCTAssertTrue(WarehouseEject.ignoresMenuEject(isKeyEquivalent: true, firstResponder: NSTextView()))
        XCTAssertTrue(WarehouseEject.ignoresMenuEject(isKeyEquivalent: true, firstResponder: NSText()))
        XCTAssertFalse(WarehouseEject.ignoresMenuEject(isKeyEquivalent: false, firstResponder: NSTextView()))
        XCTAssertFalse(WarehouseEject.ignoresMenuEject(isKeyEquivalent: true, firstResponder: NSView()))
        XCTAssertFalse(WarehouseEject.ignoresMenuEject(isKeyEquivalent: true, firstResponder: nil))
    }

    func testAbortFlags() {
        let flags = WarehouseAbortFlags()
        XCTAssertTrue(flags.isEmpty)
        flags.insert([hokkaido, jinguashi])
        XCTAssertTrue(flags.contains(hokkaido))
        XCTAssertFalse(flags.contains(otherSSD))
        flags.remove([hokkaido, jinguashi])
        XCTAssertTrue(flags.isEmpty)
    }

    func testScanStopsWhenAsked() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<5 {
            try Data("x".utf8).write(to: root.appendingPathComponent("clip\(index).mov"))
        }
        XCTAssertTrue(ReconcileService.scanDisk(root: root, shouldStop: { true }).isEmpty)
        XCTAssertEqual(ReconcileService.scanDisk(root: root, shouldStop: { false }).count, 5)
    }

    func testDatabaseCloseCheckpointsAndReopens() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rolltag-eject-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let warehouseID = UUID()
        let db = try WarehouseDatabase(rootURL: root, warehouseID: warehouseID)
        let snap = FootageSnapshot(
            id: UUID(),
            relativePath: "day1/clip.mov",
            filename: "clip.mov",
            size: 1,
            mtime: 1,
            contentHash: nil,
            phash: nil,
            status: .available,
            tags: [],
            userNotes: "",
            parentID: nil,
            duration: nil,
            width: nil,
            height: nil,
            capturedAt: nil,
            needsReanalysis: false
        )
        try db.insert(snap)
        XCTAssertFalse(db.isClosed)
        db.close()
        XCTAssertTrue(db.isClosed)
        XCTAssertThrowsError(try db.allFootage())
        db.close()

        let wal = db.databaseURL.deletingLastPathComponent().appendingPathComponent(db.databaseURL.lastPathComponent + "-wal")
        let walSize = (try? FileManager.default.attributesOfItem(atPath: wal.path)[.size] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(walSize, 0)

        let reopened = try WarehouseDatabase(rootURL: root, warehouseID: warehouseID)
        XCTAssertEqual(try reopened.allFootage().map(\.relativePath), ["day1/clip.mov"])
    }

    func testStoppedScanIsReportedAsPartial() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<6 {
            try Data("x".utf8).write(to: root.appendingPathComponent("clip\(index).mov"))
        }
        var calls = 0
        let partial = ReconcileService.scanDiskResult(root: root, shouldStop: {
            calls += 1
            return calls > 2
        })
        XCTAssertTrue(partial.stoppedEarly)
        XCTAssertLessThan(partial.entries.count, 6)
        let full = ReconcileService.scanDiskResult(root: root, shouldStop: { false })
        XCTAssertFalse(full.stoppedEarly)
        XCTAssertEqual(full.entries.count, 6)
        XCTAssertFalse(ReconcileService.scanDiskResult(root: root).stoppedEarly)
    }

    func testOneReconcilePerWarehouse() {
        XCTAssertTrue(WarehouseEject.shouldStartReconcile(hokkaido, isAvailable: true, aborted: false, running: [otherSSD]))
        XCTAssertFalse(WarehouseEject.shouldStartReconcile(hokkaido, isAvailable: true, aborted: false, running: [hokkaido]))
        XCTAssertFalse(WarehouseEject.shouldStartReconcile(hokkaido, isAvailable: false, aborted: false, running: []))
        XCTAssertFalse(WarehouseEject.shouldStartReconcile(hokkaido, isAvailable: true, aborted: true, running: []))
    }


    func testEjectingOneWarehouseLeavesItsSiblingOnline() {
        let siblings = WarehouseEject.onlineSiblings(of: hokkaido, candidates: candidates)
        XCTAssertEqual(siblings.map(\.id), [jinguashi])
        XCTAssertEqual(WarehouseEject.result(target: hokkaido, candidates: candidates), .siblingsStillOnline(["1101金瓜石"]))
        // The ejected warehouse is offline in RollTag; the sibling's availability does not change.
        let ejected: Set<UUID> = [hokkaido]
        XCTAssertFalse(WarehouseEject.isAvailable(hokkaido, folderExists: true, ejected: ejected))
        XCTAssertTrue(WarehouseEject.isAvailable(jinguashi, folderExists: true, ejected: ejected))
        XCTAssertTrue(WarehouseEject.isAvailable(otherSSD, folderExists: true, ejected: ejected))
    }

    func testSafeToEjectInFinderWhenNothingElseOnTheVolume() {
        var list = candidates
        list[2].isOnline = false
        XCTAssertEqual(WarehouseEject.result(target: hokkaido, candidates: list), .safeToEjectInFinder)
        XCTAssertEqual(WarehouseEject.result(target: otherSSD, candidates: candidates), .safeToEjectInFinder)
    }

    func testSameVolumeUsesUUIDThenPath() {
        XCTAssertTrue(VolumeKey(path: "/Volumes/DavinciSSD", uuid: "A1").matches(VolumeKey(path: "/Volumes/DavinciSSD 1", uuid: "A1")))
        XCTAssertFalse(VolumeKey(path: "/Volumes/DavinciSSD", uuid: "A1").matches(VolumeKey(path: "/Volumes/DavinciSSD", uuid: "Z9")))
        XCTAssertTrue(VolumeKey(path: "/Volumes/NAS/").matches(VolumeKey(path: "/Volumes/NAS")))
        XCTAssertFalse(VolumeKey(path: "/Volumes/NAS").matches(VolumeKey(path: "/Volumes/T7")))
    }

    func testReloadAndRescanDoNotReopenAnEjectedWarehouse() {
        // refreshOnlineState / reloadFootage / ⌘R / other volumes' mount events all go through isAvailable.
        let ejected: Set<UUID> = [hokkaido]
        XCTAssertFalse(WarehouseEject.isAvailable(hokkaido, folderExists: true, ejected: ejected))
        XCTAssertFalse(WarehouseEject.shouldStartReconcile(
            hokkaido,
            isAvailable: WarehouseEject.isAvailable(hokkaido, folderExists: true, ejected: ejected),
            aborted: false,
            running: []
        ))
        XCTAssertTrue(WarehouseEject.isAvailable(hokkaido, folderExists: true, ejected: []))
        XCTAssertFalse(WarehouseEject.isAvailable(hokkaido, folderExists: false, ejected: []))
    }

    func testRemountOfTheSameVolumeReconnects() {
        var released: [UUID: ReleasedWarehouse] = [
            hokkaido: ReleasedWarehouse(volume: volume("DavinciSSD", uuid: "A1")),
            otherSSD: ReleasedWarehouse(volume: volume("T7", uuid: "B2")),
        ]
        // The unmount notification only knows the path (the volume is gone).
        released = WarehouseEject.markingUnmounted(released, unmounted: VolumeKey(path: "/Volumes/DavinciSSD"))
        XCTAssertTrue(released[hokkaido]?.sawUnmount == true)
        XCTAssertFalse(released[otherSSD]?.sawUnmount == true)
        XCTAssertEqual(WarehouseEject.reconnectedByMount(volume("DavinciSSD", uuid: "A1"), released: released), [hokkaido])
        XCTAssertEqual(WarehouseEject.reconnectedByMount(VolumeKey(path: "/Volumes/DavinciSSD 1", uuid: "A1"), released: released), [hokkaido])
    }

    func testAnotherVolumesMountDoesNotReconnect() {
        let released = [hokkaido: ReleasedWarehouse(volume: volume("DavinciSSD", uuid: "A1"), sawUnmount: true)]
        XCTAssertTrue(WarehouseEject.reconnectedByMount(volume("T7", uuid: "B2"), released: released).isEmpty)
        XCTAssertTrue(WarehouseEject.reconnectedByMount(nil, released: released).isEmpty)
    }

    @MainActor
    func testModelEjectsOnlyThatWarehouseAndReconnects() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rolltag-eject-home-\(UUID().uuidString)")
        let rootA = home.appendingPathComponent("SSD/2026北海道之旅")
        let rootB = home.appendingPathComponent("SSD/1101金瓜石")
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PreferenceStore(homeDirectory: home)
        var file = PreferenceFile.empty
        file = store.addWarehouse(named: "2026北海道之旅", path: rootA.path, to: file)
        file = store.addWarehouse(named: "1101金瓜石", path: rootB.path, to: file)
        try store.save(file)
        let a = try XCTUnwrap(file.warehouses.first(where: { $0.path == rootA.path })?.id)
        let b = try XCTUnwrap(file.warehouses.first(where: { $0.path == rootB.path })?.id)

        let model = AppModel(store: store, catalog: TagCatalog(categories: []))
        model.preference = try store.load()
        model.refreshOnlineState()
        func online(_ id: UUID) -> Bool { model.warehouses.first(where: { $0.id == id })?.isOnline == true }
        XCTAssertTrue(online(a))
        XCTAssertTrue(online(b))
        // Temp folders sit on the boot volume: no ⏏ there, but the release itself works the same.
        XCTAssertFalse(model.showsEjectButton(for: try XCTUnwrap(model.warehouses.first(where: { $0.id == a }))))

        model.sidebarSelection = .warehouse(a)
        await model.releaseWarehouse(a)
        XCTAssertFalse(online(a))
        XCTAssertTrue(online(b), "the sibling on the same volume stays online")
        XCTAssertTrue(model.isManuallyEjected(a))
        XCTAssertEqual(model.sidebarSelection, .collection(.all))
        let thumb = rootA.appendingPathComponent(".rolltag/thumbs/late.jpg")
        XCTAssertFalse(ThumbnailWriteGate.shared.allowsWrite(to: thumb), "in-flight thumbnails skip a released warehouse")
        XCTAssertTrue(ThumbnailWriteGate.shared.allowsWrite(to: rootB.appendingPathComponent(".rolltag/thumbs/b.jpg")))
        XCTAssertEqual(model.itineraryUnavailableReason(warehouseID: a), .releasedInRollTag)
        XCTAssertEqual(model.itineraryUnavailableReason(warehouseID: b), .disconnected)
        XCTAssertEqual(model.selectedWarehouseMenuTitle, String(localized: "warehouse.eject.menu"))

        // Nothing but 「重新連上」 or a remount brings it back.
        model.refreshOnlineState()
        await model.reconcileOnlineWarehouses()
        XCTAssertFalse(online(a))
        model.sidebarSelection = .warehouse(a)
        XCTAssertEqual(model.selectedWarehouseMenuTitle, String(localized: "warehouse.reconnect.menu"))

        model.reconnectWarehouse(a)
        XCTAssertTrue(online(a))
        XCTAssertFalse(model.isManuallyEjected(a))
        XCTAssertTrue(ThumbnailWriteGate.shared.allowsWrite(to: thumb))

        // Memory only: a fresh model (app restart) has nothing ejected.
        await model.releaseWarehouse(a)
        XCTAssertFalse(online(a))
        let restarted = AppModel(store: store, catalog: TagCatalog(categories: []))
        restarted.preference = try store.load()
        restarted.refreshOnlineState()
        XCTAssertTrue(restarted.warehouses.first(where: { $0.id == a })?.isOnline == true)

        // Removing a released warehouse forgets the release.
        model.removeWarehouse(id: a)
        XCTAssertFalse(model.isManuallyEjected(a))
        XCTAssertTrue(ThumbnailWriteGate.shared.allowsWrite(to: thumb))
    }

    func testMediaInsideWarehouseRoot() {
        let root = URL(fileURLWithPath: "/Volumes/DavinciSSD/2026北海道之旅")
        XCTAssertTrue(WarehouseEject.isURL(URL(fileURLWithPath: "/Volumes/DavinciSSD/2026北海道之旅/day1/a.mov"), inside: root))
        XCTAssertFalse(WarehouseEject.isURL(URL(fileURLWithPath: "/Volumes/DavinciSSD/1101金瓜石/a.mov"), inside: root))
        XCTAssertFalse(WarehouseEject.isURL(URL(fileURLWithPath: "/Volumes/DavinciSSD/2026北海道之旅 2/a.mov"), inside: root))
        XCTAssertFalse(WarehouseEject.isURL(URL(fileURLWithPath: "/a.mov"), inside: URL(fileURLWithPath: "/")))
    }

    func testRemountWithoutSeenUnmountDoesNotReconnect() {
        // Sleep / wake or a Time Machine style mount: a mount event for the same volume, no unmount before it.
        var released = [hokkaido: ReleasedWarehouse(volume: volume("DavinciSSD", uuid: "A1"))]
        XCTAssertTrue(WarehouseEject.reconnectedByMount(volume("DavinciSSD", uuid: "A1"), released: released).isEmpty)
        // Another volume unmounting does not count either.
        released = WarehouseEject.markingUnmounted(released, unmounted: VolumeKey(path: "/Volumes/T7"))
        XCTAssertFalse(released[hokkaido]?.sawUnmount == true)
        released = WarehouseEject.markingUnmounted(released, unmounted: nil)
        XCTAssertFalse(released[hokkaido]?.sawUnmount == true)
        // Folder gone (unmount with no notification URL) counts.
        released = WarehouseEject.markingUnmounted(released, unmounted: nil, folderGone: [hokkaido])
        XCTAssertEqual(WarehouseEject.reconnectedByMount(volume("DavinciSSD", uuid: "A1"), released: released), [hokkaido])
    }

    func testItineraryMessageSaysReleasedOrDisconnected() {
        let released = WarehouseEject.itineraryUnavailableReason(releasedInRollTag: true)
        XCTAssertEqual(released, .releasedInRollTag)
        XCTAssertEqual(released.openRefusedKey, "itinerary.released.openRefused")
        XCTAssertEqual(released.menuKey, "itinerary.released.menu")
        XCTAssertEqual(released.editRefusedKey, "itinerary.released.editRefused")
        XCTAssertEqual(released.deleteRefusedKey, "itinerary.released.deleteRefused")
        let unplugged = WarehouseEject.itineraryUnavailableReason(releasedInRollTag: false)
        XCTAssertEqual(unplugged.openRefusedKey, "itinerary.offline.openRefused")
        XCTAssertEqual(unplugged.menuKey, "itinerary.offline.menu")
        XCTAssertEqual(unplugged.editRefusedKey, "itinerary.offline.editRefused")
        XCTAssertEqual(unplugged.deleteRefusedKey, "itinerary.offline.deleteRefused")
        let zhOpen = Bundle(for: AppModel.self).localizedString(forKey: released.openRefusedKey, value: nil, table: nil)
        XCTAssertNotEqual(zhOpen, released.openRefusedKey, "string exists in the catalog")
    }

    func testThumbnailGateBlocksOnlyReleasedRoot() {
        let gate = ThumbnailWriteGate()
        let hokkaidoRoot = URL(fileURLWithPath: "/Volumes/DavinciSSD/2026北海道之旅")
        let thumb = hokkaidoRoot.appendingPathComponent(".rolltag/thumbs/x.jpg")
        let siblingThumb = URL(fileURLWithPath: "/Volumes/DavinciSSD/1101金瓜石/.rolltag/thumbs/y.jpg")
        XCTAssertTrue(gate.allowsWrite(to: thumb))
        gate.block(root: hokkaidoRoot)
        XCTAssertFalse(gate.allowsWrite(to: thumb))
        XCTAssertTrue(gate.allowsWrite(to: siblingThumb))
        gate.unblock(root: hokkaidoRoot)
        XCTAssertTrue(gate.allowsWrite(to: thumb))
    }
}
