import AppKit
import XCTest
@testable import RollTag

/// 側欄「行程」的刪除、改名與離線倉庫。
@MainActor
final class ItineraryDeleteTests: XCTestCase {
    private var temp: URL!
    private var warehouseURL: URL!
    private let warehouseID = UUID()
    private let hokkaido = UUID()
    private let kyushu = UUID()

    override func setUp() async throws {
        temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ItineraryDeleteTests-\(UUID().uuidString)")
        warehouseURL = temp.appendingPathComponent("DavinciSSD")
        try FileManager.default.createDirectory(at: warehouseURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: temp.appendingPathComponent("home"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: temp)
    }

    private func record(_ id: UUID, _ name: String) -> ItineraryRecord {
        ItineraryRecord(
            id: id,
            name: name,
            source: .timeline,
            gpxFilename: nil,
            folder: "",
            memberIDs: [],
            pendingIDs: [],
            createdAt: Date(timeIntervalSince1970: 1_780_000_000)
        )
    }

    private let region = FittedMapRegion(latitude: 43.06, longitude: 141.35, latitudeDelta: 0.2, longitudeDelta: 0.2)

    /// 一個倉庫、兩趟行程，照 App 啟動時的順序讀進來。
    private func makeModel() throws -> AppModel {
        try ItineraryStore.save([record(hokkaido, "北海道"), record(kyushu, "九州")], root: warehouseURL)
        let model = AppModel(store: PreferenceStore(homeDirectory: temp.appendingPathComponent("home")), catalog: TagCatalog(categories: []))
        var preference = PreferenceFile.empty
        preference.warehouses = [WarehousePreference(id: warehouseID, name: "旅行", path: warehouseURL.path, bookmark: nil)]
        model.preference = preference
        model.refreshOnlineState()
        model.reloadFootage()
        return model
    }

    private func unplug() throws {
        try FileManager.default.moveItem(at: warehouseURL, to: temp.appendingPathComponent("unplugged"))
    }

    private func names(_ model: AppModel) -> [String] {
        model.warehouses.first?.itineraries.map(\.name) ?? []
    }

    func testDeletePersistsAndSurvivesReload() throws {
        let model = try makeModel()
        XCTAssertEqual(names(model), ["北海道", "九州"])

        XCTAssertTrue(model.deleteItinerary(warehouseID: warehouseID, itineraryID: kyushu))

        XCTAssertEqual(names(model), ["北海道"])
        XCTAssertEqual(ItineraryStore.load(root: warehouseURL).map(\.name), ["北海道"])
        model.refreshOnlineState()
        model.reloadFootage()
        XCTAssertEqual(names(model), ["北海道"])
        XCTAssertEqual(model.statusMessage, String(format: String(localized: "itinerary.deletedNamed"), locale: .current, "九州"))
    }

    func testDeletingTheOpenItineraryIsNotWrittenBackByMapRegionPersistence() throws {
        let model = try makeModel()
        model.sidebarSelection = .itinerary(warehouseID, hokkaido)
        XCTAssertEqual(model.sidebarSelection, .itinerary(warehouseID, hokkaido))
        // 地圖動過，鏡頭草稿還沒存。
        model.rememberItineraryMapRegion(region)

        XCTAssertTrue(model.deleteItinerary(warehouseID: warehouseID, itineraryID: hokkaido))

        XCTAssertEqual(model.sidebarSelection, .warehouse(warehouseID))
        XCTAssertNil(model.itineraryMapRegionDraft(for: hokkaido))
        // 地圖 onDisappear 晚一步，又帶著這趟的鏡頭位置來存。
        model.persistItineraryMapRegion(warehouseID: warehouseID, itineraryID: hokkaido, region: region)
        model.persistItineraryMapRegion(warehouseID: warehouseID, itineraryID: hokkaido)

        XCTAssertEqual(names(model), ["九州"])
        XCTAssertEqual(ItineraryStore.load(root: warehouseURL).map(\.name), ["九州"])
        model.reloadFootage()
        XCTAssertEqual(names(model), ["九州"])
    }

    func testDeleteAsksFirstAndConfirmDeletes() throws {
        let model = try makeModel()
        model.requestDeleteItinerary(warehouseID: warehouseID, itineraryID: kyushu)
        XCTAssertEqual(model.pendingItineraryDelete?.name, "九州")
        XCTAssertEqual(names(model), ["北海道", "九州"], "還沒按確認，不能先刪")

        model.cancelPendingItineraryDelete()
        XCTAssertNil(model.pendingItineraryDelete)
        XCTAssertEqual(names(model), ["北海道", "九州"])

        model.requestDeleteItinerary(warehouseID: warehouseID, itineraryID: kyushu)
        model.confirmPendingItineraryDelete()
        XCTAssertEqual(names(model), ["北海道"])
    }

    func testMenuDeleteUsesTheSelectedItinerary() throws {
        let model = try makeModel()
        XCTAssertNil(model.selectedDeletableItinerary)
        model.sidebarSelection = .itinerary(warehouseID, kyushu)
        XCTAssertEqual(model.selectedDeletableItinerary?.itineraryID, kyushu)
        model.requestDeleteSelectedItinerary()
        XCTAssertEqual(model.pendingItineraryDelete?.itineraryID, kyushu)
    }

    /// 回報的情況：SSD 卸載了，行程還列在側欄，刪了卻只換到「已刪除」提示，紀錄留著。
    func testOfflineWarehouseRefusesDeleteAndDoesNotRecreateTheFolder() throws {
        let model = try makeModel()
        try unplug()
        model.refreshOnlineState()
        model.reloadFootage()
        XCTAssertEqual(model.warehouses.first?.isOnline, false)
        XCTAssertEqual(names(model), ["北海道", "九州"], "離線還是列出來，只是變淡")

        XCTAssertFalse(model.canDeleteItinerary(warehouseID: warehouseID))
        XCTAssertFalse(model.canRenameItinerary(warehouseID: warehouseID))
        model.requestDeleteItinerary(warehouseID: warehouseID, itineraryID: kyushu)
        XCTAssertNil(model.pendingItineraryDelete)
        XCTAssertEqual(model.statusMessage, String(localized: "itinerary.offline.deleteRefused"))

        XCTAssertFalse(model.deleteItinerary(warehouseID: warehouseID, itineraryID: kyushu))
        XCTAssertEqual(names(model), ["北海道", "九州"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: warehouseURL.path), "不能在原路徑重建 .rolltag")

        model.beginRenameItinerary(warehouseID: warehouseID, itineraryID: kyushu)
        XCTAssertNil(model.itineraryRenamePrompt)
    }

    func testOfflineItineraryCannotBeOpened() throws {
        let model = try makeModel()
        try unplug()
        model.refreshOnlineState()

        model.sidebarSelection = .itinerary(warehouseID, kyushu)

        XCTAssertEqual(model.sidebarSelection, .collection(.all))
        XCTAssertEqual(
            model.statusMessage,
            String(format: String(localized: "itinerary.offline.openRefused"), locale: .current, "旅行")
        )
        XCTAssertNil(model.selectedDeletableItinerary)
    }

    func testUnplugWhileViewingMovesSelectionAwayWithoutWriting() throws {
        let model = try makeModel()
        model.sidebarSelection = .itinerary(warehouseID, hokkaido)
        model.rememberItineraryMapRegion(region)
        model.requestDeleteItinerary(warehouseID: warehouseID, itineraryID: kyushu)
        XCTAssertNotNil(model.pendingItineraryDelete)

        try unplug()
        model.refreshOnlineState()

        XCTAssertEqual(model.sidebarSelection, .collection(.all))
        XCTAssertNil(model.pendingItineraryDelete, "離線後問刪除的對話框要收掉")
        XCTAssertFalse(FileManager.default.fileExists(atPath: warehouseURL.path), "離開行程時不寫鏡頭位置")
    }

    func testRowsComeBackWhenTheDiskIsReconnected() throws {
        let model = try makeModel()
        try unplug()
        model.refreshOnlineState()
        XCTAssertFalse(model.canDeleteItinerary(warehouseID: warehouseID))

        try FileManager.default.moveItem(at: temp.appendingPathComponent("unplugged"), to: warehouseURL)
        model.refreshOnlineState()
        model.reloadFootage()

        XCTAssertTrue(model.canDeleteItinerary(warehouseID: warehouseID))
        model.sidebarSelection = .itinerary(warehouseID, kyushu)
        XCTAssertEqual(model.sidebarSelection, .itinerary(warehouseID, kyushu))
    }

    func testDeleteRecordDoesNotTouchMediaFiles() throws {
        let photo = warehouseURL.appendingPathComponent("IMG_0001.JPG")
        try Data([0xFF, 0xD8, 0xFF]).write(to: photo)
        let model = try makeModel()
        XCTAssertTrue(model.deleteItinerary(warehouseID: warehouseID, itineraryID: hokkaido))
        XCTAssertTrue(FileManager.default.fileExists(atPath: photo.path))
    }

    // MARK: - 確認過的位置

    private func snapshot(_ name: String, at minutes: Double, gps: Bool) -> FootageSnapshot {
        FootageSnapshot(
            id: UUID(),
            relativePath: name,
            filename: name,
            size: 1,
            mtime: 1,
            contentHash: "h-\(name)",
            phash: nil,
            status: .available,
            tags: [],
            userNotes: "",
            parentID: nil,
            duration: nil,
            width: 10,
            height: 10,
            capturedAt: Date(timeIntervalSince1970: 1_780_000_000 + minutes * 60),
            needsReanalysis: false,
            capturedAtHasTimeZone: true,
            latitude: gps ? 43.0618 : nil,
            longitude: gps ? 141.3545 : nil,
            gpsSource: gps ? .header : nil
        )
    }

    /// 回報的資料遺失：「是在這個地方嗎？」確認後寫成舊的 .itinerary，下次重新載入就被當亂猜的清掉、又回到待確認。
    func testConfirmedLocationSurvivesReloadAndItineraryDelete() throws {
        let db = try WarehouseDatabase(rootURL: warehouseURL, warehouseID: warehouseID)
        let pending = snapshot("DSC00002.JPG", at: 10, gps: false)
        try db.insert(snapshot("IMG_0001.JPG", at: 0, gps: true))
        try db.insert(pending)
        try db.insert(snapshot("IMG_0003.JPG", at: 20, gps: true))

        let model = AppModel(store: PreferenceStore(homeDirectory: temp.appendingPathComponent("home")), catalog: TagCatalog(categories: []))
        var preference = PreferenceFile.empty
        preference.warehouses = [WarehousePreference(id: warehouseID, name: "旅行", path: warehouseURL.path, bookmark: nil)]
        model.preference = preference
        model.refreshOnlineState()
        model.reloadFootage()

        model.createTimelineItinerary(warehouseID: warehouseID, folder: "")
        guard case .itinerary(_, let itineraryID) = model.sidebarSelection else {
            return XCTFail("沒建出行程")
        }
        XCTAssertEqual(model.currentItinerary?.pendingIDs, [pending.id])
        model.selectedIDs = [pending.id]
        model.focusedFootageID = pending.id
        XCTAssertTrue(model.canConfirmItineraryLocation)
        model.confirmItineraryLocation()

        func stored() -> Footage? {
            model.warehouses.first?.footage.first(where: { $0.id == pending.id })
        }
        XCTAssertEqual(stored()?.captureMetadata.resolvedGPSSource, .itineraryConfirmed)

        model.reloadFootage()
        XCTAssertEqual(stored()?.latitude ?? 0, 43.0618, accuracy: 0.001, "重新載入後位置還在")
        XCTAssertEqual(stored()?.captureMetadata.resolvedGPSSource, .itineraryConfirmed)
        XCTAssertEqual(model.currentItinerary?.pendingIDs, [], "不再回到待確認")

        XCTAssertTrue(model.deleteItinerary(warehouseID: warehouseID, itineraryID: itineraryID))
        model.refreshOnlineState()
        model.reloadFootage()
        XCTAssertEqual(stored()?.latitude ?? 0, 43.0618, accuracy: 0.001, "刪掉行程後位置仍保留")
        XCTAssertEqual(stored()?.captureMetadata.resolvedGPSSource, .itineraryConfirmed)
    }

    func testConfirmedLocationIsNotAGuessAnchor() {
        var item = Footage(
            id: UUID(), warehouseID: warehouseID, relativePath: "a.jpg", filename: "a.jpg", size: 1, mtime: 1,
            contentHash: "h", phash: nil, status: .available, duration: nil, width: 10, height: 10,
            createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0),
            parentID: nil, userNotes: "", tags: [], capturedAt: nil
        )
        item.latitude = 43
        item.longitude = 141
        item.gpsSource = .itineraryConfirmed
        XCTAssertTrue(item.captureMetadata.hasGPS)
        XCTAssertFalse(ItineraryBuilder.isReliableGPSAnchor(item))
        item.gpsSource = .user
        XCTAssertTrue(ItineraryBuilder.isReliableGPSAnchor(item))
    }

    // MARK: - 只在倉庫資料夾還在時寫 .rolltag

    func testSidecarSaveRefusesMissingWarehouseRoot() throws {
        let gone = temp.appendingPathComponent("NetworkShare/旅行")
        XCTAssertThrowsError(try ItineraryStore.save([record(hokkaido, "北海道")], root: gone)) { error in
            XCTAssertEqual(error as? WarehouseSidecarError, .warehouseRootMissing(gone.path))
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
        XCTAssertThrowsError(try RetouchStore.save([hokkaido], root: gone))
        XCTAssertFalse(FileManager.default.fileExists(atPath: gone.path), "不能把倉庫路徑重建出來")
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.appendingPathComponent("NetworkShare").path))

        // 倉庫在、.rolltag 還沒有：只建 .rolltag 這一層；已存在也照常寫。
        try ItineraryStore.save([record(hokkaido, "北海道")], root: warehouseURL)
        try ItineraryStore.save([record(kyushu, "九州")], root: warehouseURL)
        try RetouchStore.save([kyushu], root: warehouseURL)
        XCTAssertEqual(ItineraryStore.load(root: warehouseURL).map(\.name), ["九州"])
        XCTAssertEqual(RetouchStore.load(root: warehouseURL), [kyushu])
    }

    // MARK: - Pure policy

    func testOfflinePolicy() {
        XCTAssertTrue(ItineraryOfflinePolicy.canOpen(warehouseOnline: true))
        XCTAssertTrue(ItineraryOfflinePolicy.canRename(warehouseOnline: true))
        XCTAssertTrue(ItineraryOfflinePolicy.canDelete(warehouseOnline: true))
        XCTAssertTrue(ItineraryOfflinePolicy.canPersistMapRegion(warehouseOnline: true))
        XCTAssertFalse(ItineraryOfflinePolicy.canOpen(warehouseOnline: false))
        XCTAssertFalse(ItineraryOfflinePolicy.canRename(warehouseOnline: false))
        XCTAssertFalse(ItineraryOfflinePolicy.canDelete(warehouseOnline: false))
        XCTAssertFalse(ItineraryOfflinePolicy.canPersistMapRegion(warehouseOnline: false))
    }

    func testOfflineFallbackOnlyMovesAwayFromThatWarehousesItinerary() {
        let other = UUID()
        XCTAssertEqual(
            ItineraryOfflinePolicy.fallbackSelection(.itinerary(warehouseID, hokkaido), offlineWarehouseIDs: [warehouseID]),
            .collection(.all)
        )
        XCTAssertNil(ItineraryOfflinePolicy.fallbackSelection(.itinerary(other, hokkaido), offlineWarehouseIDs: [warehouseID]))
        XCTAssertNil(ItineraryOfflinePolicy.fallbackSelection(.warehouse(warehouseID), offlineWarehouseIDs: [warehouseID]))
        XCTAssertNil(ItineraryOfflinePolicy.fallbackSelection(.collection(.all), offlineWarehouseIDs: [warehouseID]))
    }

    func testDiskNameForOfflineHint() {
        XCTAssertEqual(ItineraryOfflinePolicy.diskName(warehousePath: "/Volumes/DavinciSSD/2026 北海道", warehouseName: "北海道"), "DavinciSSD")
        XCTAssertEqual(ItineraryOfflinePolicy.diskName(warehousePath: "/Users/tick/Pictures/旅行", warehouseName: "旅行"), "旅行")
        XCTAssertEqual(
            ItineraryOfflinePolicy.diskName(warehousePath: "/Volumes/DavinciSSD", warehouseName: "x", knownVolumeName: "Davinci SSD"),
            "Davinci SSD"
        )
    }

    func testSidebarDeleteKeyPolicy() {
        func allows(
            _ modifiers: NSEvent.ModifierFlags = [],
            keyCode: UInt16 = ShortcutKeys.delete,
            window: ShortcutKeyWindow = .library,
            sidebarFocused: Bool = true,
            editing: Bool = false,
            selected: Bool = true
        ) -> Bool {
            ShortcutKeyPolicy.allowsSidebarItineraryDelete(
                window: window,
                keyCode: keyCode,
                modifiers: modifiers,
                sidebarFocused: sidebarFocused,
                isEditingText: editing,
                itinerarySelected: selected
            )
        }
        XCTAssertTrue(allows())
        XCTAssertTrue(allows(.command))
        XCTAssertTrue(allows([.command, .capsLock, .numericPad]), "大寫鎖定不算修飾鍵")
        XCTAssertFalse(allows(.option), "⌥⌫ 留給文字編輯")
        XCTAssertFalse(allows([.command, .shift]))
        XCTAssertFalse(allows(keyCode: ShortcutKeys.escape))
        XCTAssertFalse(allows(sidebarFocused: false), "焦點在格線時 ⌫ 不刪行程")
        XCTAssertFalse(allows(editing: true), "搜尋欄裡的 ⌘⌫ 照常刪字")
        XCTAssertFalse(allows(selected: false))
        XCTAssertFalse(allows(window: .playerStage))
        XCTAssertFalse(allows(window: .settings))
    }
}
