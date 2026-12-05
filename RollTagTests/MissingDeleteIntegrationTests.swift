import AppKit
import XCTest
@testable import RollTag

@MainActor
/// QA 的整合測試：用真的倉庫資料庫跑「刪除找不到的紀錄」。只刪紀錄、不碰檔案；沒接上的倉庫略過。
final class MissingDeleteIntegrationTests: XCTestCase {
    private var temp: URL!
    private var urlA: URL!
    private var urlB: URL!
    private let whA = UUID()
    private let whB = UUID()

    override func setUp() async throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("MissingDelete-\(UUID().uuidString)")
        urlA = temp.appendingPathComponent("A")
        urlB = temp.appendingPathComponent("B")
        for u in [urlA!, urlB!, temp.appendingPathComponent("home")] {
            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        }
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: temp) }

    private func snap(_ name: String, _ status: FootageStatus, captured: Double? = 0) -> FootageSnapshot {
        FootageSnapshot(id: UUID(), relativePath: name, filename: name, size: 3, mtime: 1, contentHash: "h-\(name)",
                        phash: nil, status: status, tags: [], userNotes: "", parentID: nil, duration: nil,
                        width: 10, height: 10, capturedAt: captured.map { Date(timeIntervalSince1970: 1_780_000_000 + $0) },
                        needsReanalysis: false, capturedAtHasTimeZone: true, latitude: nil, longitude: nil, gpsSource: nil)
    }

    private func makeModel() -> AppModel {
        let model = AppModel(store: PreferenceStore(homeDirectory: temp.appendingPathComponent("home")), catalog: TagCatalog(categories: []))
        var p = PreferenceFile.empty
        p.warehouses = [WarehousePreference(id: whA, name: "A", path: urlA.path, bookmark: nil),
                        WarehousePreference(id: whB, name: "B", path: urlB.path, bookmark: nil)]
        model.preference = p
        model.refreshOnlineState()
        model.reloadFootage()
        return model
    }

    private func exists(_ m: AppModel, _ id: UUID) -> Bool { m.footage(id: id) != nil }

    func testSingleMissingDeletesImmediatelyAndAvailableFileUntouched() throws {
        let dbA = try WarehouseDatabase(rootURL: urlA, warehouseID: whA)
        let miss = snap("gone.mov", .missing); let avail = snap("here.mov", .available)
        try dbA.insert(miss); try dbA.insert(avail)
        let file = urlA.appendingPathComponent("here.mov"); try Data([1, 2, 3]).write(to: file)
        // stale: record says missing but a file with that name exists -> still must not be touched
        let staleFile = urlA.appendingPathComponent("gone.mov"); try Data([1]).write(to: staleFile)
        let m = makeModel()
        XCTAssertTrue(exists(m, miss.id))
        m.selectedIDs = [miss.id, avail.id]
        m.focusedFootageID = miss.id
        XCTAssertEqual(m.missingDeleteCount(clicked: miss.id), 1)
        m.requestDeleteMissing(clicked: miss.id)
        XCTAssertNil(m.pendingMissingDeleteIDs)
        XCTAssertFalse(exists(m, miss.id))
        XCTAssertTrue(exists(m, avail.id))
        XCTAssertEqual(m.selectedIDs, [avail.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staleFile.path))
        m.reloadFootage()
        XCTAssertFalse(exists(m, miss.id), "persisted")
    }

    func testMixedSelectionAsksWithMissingCountOnly() throws {
        let dbA = try WarehouseDatabase(rootURL: urlA, warehouseID: whA)
        let m1 = snap("1.mov", .missing), m2 = snap("2.mov", .missing), m3 = snap("3.mov", .missing), av = snap("4.mov", .available)
        for s in [m1, m2, m3, av] { try dbA.insert(s) }
        let m = makeModel()
        m.selectedIDs = [m1.id, m2.id, av.id]
        XCTAssertEqual(m.missingDeleteCount(clicked: av.id), 2, "clicked available inside selection")
        XCTAssertEqual(m.missingDeleteCount(clicked: m3.id), 1, "clicked outside selection")
        m.requestDeleteMissing(clicked: av.id)
        XCTAssertEqual(m.pendingMissingDeleteIDs, [m1.id, m2.id])
        // second request while pending is ignored
        m.requestDeleteMissing(clicked: m3.id)
        XCTAssertEqual(m.pendingMissingDeleteIDs, [m1.id, m2.id])
        m.cancelMissingDelete()
        XCTAssertTrue(exists(m, m1.id))
        m.requestDeleteMissingInSelection()
        XCTAssertEqual(m.pendingMissingDeleteIDs?.count, 2)
        m.confirmDeleteMissing()
        XCTAssertNil(m.pendingMissingDeleteIDs)
        XCTAssertFalse(exists(m, m1.id)); XCTAssertFalse(exists(m, m2.id))
        XCTAssertTrue(exists(m, m3.id)); XCTAssertTrue(exists(m, av.id))
        XCTAssertEqual(m.selectedIDs, [av.id])
    }

    func testAllAvailableDoesNothing() throws {
        let dbA = try WarehouseDatabase(rootURL: urlA, warehouseID: whA)
        let a1 = snap("1.mov", .available), a2 = snap("2.mov", .available)
        try dbA.insert(a1); try dbA.insert(a2)
        let m = makeModel()
        m.selectedIDs = [a1.id, a2.id]
        XCTAssertEqual(m.missingDeleteCount(clicked: a1.id), 0)
        m.requestDeleteMissingInSelection()
        m.requestDeleteMissing(clicked: a1.id)
        m.requestDeleteMissing([a1.id, a2.id])
        XCTAssertNil(m.pendingMissingDeleteIDs)
        XCTAssertTrue(exists(m, a1.id)); XCTAssertTrue(exists(m, a2.id))
    }

    func testTwoWarehousesBothOnlineDeletesAcross() throws {
        let dbA = try WarehouseDatabase(rootURL: urlA, warehouseID: whA)
        let dbB = try WarehouseDatabase(rootURL: urlB, warehouseID: whB)
        let ma = snap("a.mov", .missing), mb = snap("b.mov", .missing)
        try dbA.insert(ma); try dbB.insert(mb)
        let m = makeModel()
        m.selectedIDs = [ma.id, mb.id]
        m.requestDeleteMissingInSelection()
        XCTAssertEqual(m.pendingMissingDeleteIDs, [ma.id, mb.id])
        m.confirmDeleteMissing()
        XCTAssertFalse(exists(m, ma.id)); XCTAssertFalse(exists(m, mb.id))
    }

    func testOfflineWarehouseIsSkippedAndOnlineRecordsAreDeleted() throws {
        let dbA = try WarehouseDatabase(rootURL: urlA, warehouseID: whA)
        let dbB = try WarehouseDatabase(rootURL: urlB, warehouseID: whB)
        let ma = snap("a.mov", .missing), mb = snap("b.mov", .missing), ma2 = snap("a2.mov", .missing)
        try dbA.insert(ma); try dbA.insert(ma2); try dbB.insert(mb)
        let m = makeModel()
        m.selectedIDs = [ma.id, mb.id]
        m.requestDeleteMissingInSelection()
        XCTAssertEqual(m.pendingMissingDeleteIDs, [ma.id, mb.id])
        let unplugged = temp.appendingPathComponent("unplugged")
        try FileManager.default.moveItem(at: urlB, to: unplugged)
        m.refreshOnlineState()
        XCTAssertNil(m.pendingMissingDeleteIDs, "pending cleared when B goes offline")
        XCTAssertEqual(m.missingDeleteDialogCount, 2, "title keeps the last count while the dialog closes")
        XCTAssertTrue(exists(m, mb.id), "offline warehouse keeps its records in memory")

        // 一筆在線、一筆離線：在線那筆直接刪，離線那筆略過並在狀態列說。
        m.requestDeleteMissing([ma.id, mb.id])
        XCTAssertNil(m.pendingMissingDeleteIDs, "only one deletable record, no dialog")
        XCTAssertFalse(exists(m, ma.id))
        XCTAssertTrue(exists(m, mb.id))
        XCTAssertTrue(m.statusMessage.contains("1"), m.statusMessage)

        // 兩筆在線 + 一筆離線：確認框只算在線的兩筆。
        let ma3 = snap("a3.mov", .missing)
        try dbA.insert(ma3)
        m.reloadFootage()
        m.requestDeleteMissing([ma2.id, ma3.id, mb.id])
        XCTAssertEqual(m.pendingMissingDeleteIDs, [ma2.id, ma3.id])
        XCTAssertEqual(m.missingDeleteDialogCount, 2)
        m.confirmDeleteMissing()
        XCTAssertFalse(exists(m, ma2.id)); XCTAssertFalse(exists(m, ma3.id))
        XCTAssertTrue(exists(m, mb.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: urlB.path), "did not recreate offline warehouse")

        // 只有離線的：什麼都不刪，也不跳確認框。
        m.requestDeleteMissing([mb.id])
        XCTAssertNil(m.pendingMissingDeleteIDs)
        XCTAssertTrue(exists(m, mb.id))

        // B 的紀錄還在它自己的資料庫裡。
        try FileManager.default.moveItem(at: unplugged, to: urlB)
        let reopened = try WarehouseDatabase(rootURL: urlB, warehouseID: whB)
        XCTAssertTrue(try reopened.allFootage().contains { $0.id == mb.id })
    }

    func testDeleteAllVisibleMissingWithAnOfflineWarehousePresent() throws {
        let dbA = try WarehouseDatabase(rootURL: urlA, warehouseID: whA)
        let dbB = try WarehouseDatabase(rootURL: urlB, warehouseID: whB)
        let a1 = snap("a1.mov", .missing), a2 = snap("a2.mov", .missing), b1 = snap("b1.mov", .missing)
        try dbA.insert(a1); try dbA.insert(a2); try dbB.insert(b1)
        let m = makeModel()
        try FileManager.default.moveItem(at: urlB, to: temp.appendingPathComponent("unplugged"))
        m.refreshOnlineState()
        m.sidebarSelection = .collection(.missing)
        XCTAssertTrue(m.visibleMissingIDs.isSuperset(of: [a1.id, a2.id]))
        m.proposeDeleteAllVisibleMissing()
        XCTAssertEqual(m.pendingMissingDeleteIDs, [a1.id, a2.id], "offline B is never in the dialog count")
        m.confirmDeleteMissing()
        XCTAssertFalse(exists(m, a1.id)); XCTAssertFalse(exists(m, a2.id))
        XCTAssertTrue(exists(m, b1.id))
    }

    func testFocusMovesToNextVisibleItemAfterDelete() throws {
        let dbA = try WarehouseDatabase(rootURL: urlA, warehouseID: whA)
        let m1 = snap("1.mov", .missing, captured: 1), m2 = snap("2.mov", .missing, captured: 2), m3 = snap("3.mov", .missing, captured: 3)
        for s in [m1, m2, m3] { try dbA.insert(s) }
        let m = makeModel()
        m.sidebarSelection = .collection(.missing)
        let order = m.visibleResults.map(\.id)
        XCTAssertEqual(order, [m1.id, m2.id, m3.id], "default sort: capture time, oldest first")
        m.selectedIDs = [m2.id]
        m.focusedFootageID = m2.id
        m.requestDeleteMissingInSelection()
        XCTAssertEqual(m.selectedIDs, [m3.id])
        XCTAssertEqual(m.focusedFootageID, m3.id)
        m.requestDeleteMissingInSelection()
        XCTAssertEqual(m.selectedIDs, [m1.id], "last one deleted: move back")
        XCTAssertEqual(m.focusedFootageID, m1.id)
    }

    func testDeleteAllVisibleMissingSingle() throws {
        let dbA = try WarehouseDatabase(rootURL: urlA, warehouseID: whA)
        let ma = snap("a.mov", .missing)
        try dbA.insert(ma)
        let m = makeModel()
        m.sidebarSelection = .collection(.missing)
        XCTAssertEqual(m.visibleMissingIDs, [ma.id])
        m.proposeDeleteAllVisibleMissing()
        XCTAssertNil(m.pendingMissingDeleteIDs, "one record: no dialog")
        XCTAssertFalse(exists(m, ma.id))
    }

    func testDefaultSortNilCapturedAtGoesLast() {
        let m = AppModel(store: PreferenceStore(homeDirectory: temp.appendingPathComponent("home")), catalog: TagCatalog(categories: []))
        XCTAssertEqual(m.librarySort, .capturedAt); XCTAssertTrue(m.sortAscending)
        func f(_ n: String, _ c: Double?) -> ScoredFootage {
            let foot = Footage(id: UUID(), warehouseID: whA, relativePath: n, filename: n, size: 1, mtime: 1, contentHash: "h",
                               phash: nil, status: .available, duration: 1, width: 10, height: 10,
                               createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0),
                               parentID: nil, userNotes: "", tags: [], capturedAt: c.map { Date(timeIntervalSince1970: $0) })
            return ScoredFootage(footage: foot, score: 1, warehouseName: "A", warehousePath: "/A", isOnline: true)
        }
        let items = [f("nil1", nil), f("late", 200), f("early", 100), f("nil0", nil)]
        let asc = SearchService.ordered(items, sort: .capturedAt, ascending: true).map(\.footage.filename)
        let desc = SearchService.ordered(items, sort: .capturedAt, ascending: false).map(\.footage.filename)
        XCTAssertEqual(Array(asc.prefix(2)), ["early", "late"])
        XCTAssertEqual(Array(desc.prefix(2)), ["late", "early"])
    }
}
