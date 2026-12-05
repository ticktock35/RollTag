import XCTest
@testable import RollTag

final class DuplicateIndexTests: XCTestCase {
    private let onlineID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private let offlineID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    private let ejectedID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!

    func testOnlyConnectedWarehousesListGroups() {
        let online = warehouse(onlineID, isOnline: true)
        let unplugged = warehouse(offlineID, isOnline: false)
        // Ejected (or being ejected) in RollTag: the folder is still there, but the warehouse is not available.
        let ejected = warehouse(
            ejectedID,
            isOnline: WarehouseEject.isAvailable(ejectedID, folderExists: true, ejected: [ejectedID])
        )
        let groups = DuplicateIndex.resolve(warehouses: [online, unplugged, ejected], scopes: [])
        XCTAssertEqual(groups.map(\.warehouseID), [onlineID])

        // The sidebar count is what the list shows.
        let counts = FootageFilter.collectionCounts(warehouses: [online, unplugged, ejected], scopes: [], duplicateGroups: groups.count)
        XCTAssertEqual(counts.duplicates, 1)
    }

    func testGroupsComeBackWhenTheWarehouseReconnects() {
        let away = warehouse(offlineID, isOnline: false)
        XCTAssertTrue(DuplicateIndex.resolve(warehouses: [away], scopes: []).isEmpty)
        let back = away.updating(isOnline: true)
        let groups = DuplicateIndex.resolve(warehouses: [back], scopes: [])
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.group.id, away.groups.first?.id)
        XCTAssertEqual(groups.first?.group.resolution, .unresolved)
    }

    func testSelectionAndPendingDeleteDropAVanishedGroup() {
        let online = warehouse(onlineID, isOnline: true)
        let leaving = warehouse(offlineID, isOnline: true)
        let before = DuplicateIndex.resolve(warehouses: [online, leaving], scopes: [])
        let leavingGroup = leaving.groups[0].id
        XCTAssertEqual(DuplicateIndex.listed(leavingGroup, in: before), leavingGroup)

        let after = DuplicateIndex.resolve(warehouses: [online, leaving.updating(isOnline: false)], scopes: [])
        XCTAssertNil(DuplicateIndex.listed(leavingGroup, in: after))
        XCTAssertEqual(DuplicateIndex.listed(online.groups[0].id, in: after), online.groups[0].id)
        XCTAssertNil(DuplicateIndex.listed(nil, in: after))
    }

    func testMembersThatAreNotAvailableDoNotCount() {
        let base = warehouse(onlineID, isOnline: true)
        var gone = base.footage[1]
        gone.status = .missing
        let third = clip(warehouseID: onlineID, path: "trip/c.mov")
        var group = base.groups[0]
        group.memberIDs.append(third.id)
        let three = WarehouseRuntime(
            preference: base.preference, isOnline: true, isReconciling: false,
            footage: [base.footage[0], gone, third], groups: [group]
        )
        let listed = DuplicateIndex.resolve(warehouses: [three], scopes: [])
        XCTAssertEqual(listed.first?.members.map(\.id), [base.footage[0].id, third.id])

        let two = WarehouseRuntime(
            preference: base.preference, isOnline: true, isReconciling: false,
            footage: [base.footage[0], gone], groups: [base.groups[0]]
        )
        XCTAssertTrue(DuplicateIndex.resolve(warehouses: [two], scopes: []).isEmpty)
    }

    func testPendingTrashFollowsTheListedGroup() {
        let online = warehouse(onlineID, isOnline: true)
        let group = online.groups[0]
        let keeper = online.footage[0]
        let pending = DuplicateKeepRequest(warehouseID: onlineID, group: group, keeperID: keeper.id, keeperName: keeper.filename, otherCount: 5)
        let listed = DuplicateIndex.resolve(warehouses: [online], scopes: [])
        let refreshed = DuplicateIndex.refreshed(pending, in: listed)
        XCTAssertEqual(refreshed?.otherCount, 1)
        XCTAssertEqual(refreshed?.group.id, group.id)

        XCTAssertNil(DuplicateIndex.refreshed(pending, in: []))
        var otherKeeper = pending
        otherKeeper.keeperID = UUID()
        XCTAssertNil(DuplicateIndex.refreshed(otherKeeper, in: listed))
    }

    private func warehouse(_ id: UUID, isOnline: Bool) -> WarehouseRuntime {
        let a = clip(warehouseID: id, path: "trip/a.mov")
        let b = clip(warehouseID: id, path: "trip/b.mov")
        let group = DuplicateGroup(id: UUID(), contentHash: "same", resolution: .unresolved, memberIDs: [a.id, b.id])
        return WarehouseRuntime(
            preference: WarehousePreference(id: id, name: "W", path: "/tmp/w-\(id.uuidString)", bookmark: nil),
            isOnline: isOnline,
            isReconciling: false,
            footage: [a, b],
            groups: [group]
        )
    }

    private func clip(warehouseID: UUID, path: String) -> Footage {
        Footage(
            id: UUID(),
            warehouseID: warehouseID,
            relativePath: path,
            filename: (path as NSString).lastPathComponent,
            size: 1,
            mtime: 1,
            contentHash: "same",
            phash: nil,
            status: .available,
            duration: 1,
            width: 10,
            height: 10,
            createdAt: Date(timeIntervalSince1970: 0),
            updatedAt: Date(timeIntervalSince1970: 0),
            parentID: nil,
            userNotes: "",
            tags: [],
            capturedAt: nil
        )
    }
}
