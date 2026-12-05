import AppKit
import XCTest
@testable import RollTag

/// 媒體格的「刪除」只刪找不到的紀錄，永遠不碰檔案。
final class FootageDeleteTests: XCTestCase {
    private let a = UUID()
    private let b = UUID()
    private let c = UUID()

    private var statuses: [UUID: FootageStatus] { [a: .missing, b: .missing, c: .available] }

    // MARK: - 要刪哪些

    func testClickedItemInsideSelectionUsesWholeSelection() {
        XCTAssertEqual(MissingDeletePolicy.candidateIDs(clicked: a, selectedIDs: [a, b, c]), [a, b, c])
        XCTAssertEqual(
            MissingDeletePolicy.targetIDs(clicked: a, selectedIDs: [a, b, c]) { self.statuses[$0] },
            [a, b]
        )
    }

    func testClickedItemOutsideSelectionUsesOnlyThatItem() {
        XCTAssertEqual(MissingDeletePolicy.candidateIDs(clicked: b, selectedIDs: [a, c]), [b])
        XCTAssertEqual(MissingDeletePolicy.targetIDs(clicked: b, selectedIDs: [a, c]) { self.statuses[$0] }, [b])
        XCTAssertEqual(MissingDeletePolicy.candidateIDs(clicked: a, selectedIDs: []), [a])
    }

    func testAvailableFilesAreNeverTargets() {
        XCTAssertEqual(MissingDeletePolicy.targetIDs(clicked: c, selectedIDs: []) { self.statuses[$0] }, [])
        XCTAssertEqual(MissingDeletePolicy.targetIDs(clicked: c, selectedIDs: [c]) { self.statuses[$0] }, [])
        XCTAssertEqual(MissingDeletePolicy.missingIDs(in: [c]) { _ in .available }, [])
    }

    func testMixedSelectionQuietlyKeepsOnlyMissingRecords() {
        let unknown = UUID()
        XCTAssertEqual(MissingDeletePolicy.missingIDs(in: [a, b, c, unknown]) { self.statuses[$0] }, [a, b])
        XCTAssertEqual(MissingDeletePolicy.targetIDs(clicked: c, selectedIDs: [a, c]) { self.statuses[$0] }, [a])
    }

    // MARK: - 要不要先問

    func testOneRecordDeletesImmediatelyAndMoreThanOneAsks() {
        XCTAssertFalse(MissingDeletePolicy.needsConfirmation(count: 0))
        XCTAssertFalse(MissingDeletePolicy.needsConfirmation(count: 1))
        XCTAssertTrue(MissingDeletePolicy.needsConfirmation(count: 2))
        XCTAssertTrue(MissingDeletePolicy.needsConfirmation(count: 50))
    }

    func testMixedSelectionCountsOnlyMissingForConfirmation() {
        let targets = MissingDeletePolicy.targetIDs(clicked: a, selectedIDs: [a, c]) { self.statuses[$0] }
        XCTAssertEqual(targets.count, 1)
        XCTAssertFalse(MissingDeletePolicy.needsConfirmation(count: targets.count))
    }

    // MARK: - 倉庫沒接上

    func testOfflineRecordsAreSkippedNotRefused() {
        let split = MissingDeletePolicy.split([a, b, c]) { $0 != b }
        XCTAssertEqual(split.deletable, [a, c])
        XCTAssertEqual(split.offline, [b])
        XCTAssertFalse(MissingDeletePolicy.needsConfirmation(count: MissingDeletePolicy.split([a, b]) { $0 == a }.deletable.count))
    }

    // MARK: - 刪完焦點去哪

    func testFocusMovesToNextVisibleItem() {
        let d = UUID(), e = UUID()
        XCTAssertEqual(MissingDeletePolicy.nextFocus(order: [a, b, c, d], removed: [b], anchor: b), c)
        XCTAssertEqual(MissingDeletePolicy.nextFocus(order: [a, b, c, d], removed: [b, c], anchor: b), d)
        XCTAssertEqual(MissingDeletePolicy.nextFocus(order: [a, b, c, d, e], removed: [b, d], anchor: d), e)
    }

    func testFocusMovesBackWhenTheLastItemWasDeleted() {
        XCTAssertEqual(MissingDeletePolicy.nextFocus(order: [a, b, c], removed: [c], anchor: c), b)
        XCTAssertEqual(MissingDeletePolicy.nextFocus(order: [a, b, c], removed: [b, c], anchor: c), a)
        XCTAssertNil(MissingDeletePolicy.nextFocus(order: [a, b], removed: [a, b], anchor: a))
    }

    func testFocusWithoutAnchorStartsAtFirstRemoved() {
        XCTAssertEqual(MissingDeletePolicy.nextFocus(order: [a, b, c], removed: [b], anchor: nil), c)
    }

    func testFocusStaysInsideRemainingSelection() {
        let d = UUID()
        let next = MissingDeletePolicy.nextFocus(order: [a, b, c, d], removed: [a], anchor: a) { $0 == d }
        XCTAssertEqual(next, d)
    }

    // MARK: - ⌘⌫

    private func allowsGridDelete(
        window: ShortcutKeyWindow = .library,
        keyCode: UInt16 = ShortcutKeys.delete,
        modifiers: NSEvent.ModifierFlags = .command,
        sidebarFocused: Bool = false,
        gridHasFocus: Bool = true,
        isEditingText: Bool = false,
        isFullscreen: Bool = false,
        duplicatesActive: Bool = false,
        hasMissingSelection: Bool = true
    ) -> Bool {
        ShortcutKeyPolicy.allowsGridDelete(
            window: window,
            keyCode: keyCode,
            modifiers: modifiers,
            sidebarFocused: sidebarFocused,
            gridHasFocus: gridHasFocus,
            isEditingText: isEditingText,
            isFullscreen: isFullscreen,
            duplicatesActive: duplicatesActive,
            hasMissingSelection: hasMissingSelection
        )
    }

    func testCommandDeleteInFocusedGridDeletesMissingSelection() {
        XCTAssertTrue(allowsGridDelete())
        XCTAssertTrue(allowsGridDelete(modifiers: [.command, .capsLock]))
    }

    func testNoMissingInSelectionLetsTheKeyPass() {
        XCTAssertFalse(allowsGridDelete(hasMissingSelection: false))
    }

    func testPlainDeleteAndOtherModifiersDoNotDelete() {
        XCTAssertFalse(allowsGridDelete(modifiers: []))
        XCTAssertFalse(allowsGridDelete(modifiers: [.command, .shift]))
        XCTAssertFalse(allowsGridDelete(modifiers: [.command, .option]))
        XCTAssertFalse(allowsGridDelete(keyCode: 0))
    }

    func testGridDeleteStaysOutOfTheSidebarTextFieldsAndOtherWindows() {
        XCTAssertFalse(allowsGridDelete(sidebarFocused: true))
        XCTAssertFalse(allowsGridDelete(gridHasFocus: false))
        XCTAssertFalse(allowsGridDelete(isEditingText: true))
        XCTAssertFalse(allowsGridDelete(isFullscreen: true))
        XCTAssertFalse(allowsGridDelete(duplicatesActive: true))
        for window in [ShortcutKeyWindow.playerStage, .settings, .trim, .sheet, .other] {
            XCTAssertFalse(allowsGridDelete(window: window), "\(window)")
        }
    }

    func testSidebarItineraryDeleteAndGridDeleteNeverBothFire() {
        for sidebarFocused in [false, true] {
            for gridFocused in [false, true] {
                let itinerary = ShortcutKeyPolicy.allowsSidebarItineraryDelete(
                    window: .library,
                    keyCode: ShortcutKeys.delete,
                    modifiers: .command,
                    sidebarFocused: sidebarFocused,
                    isEditingText: false,
                    itinerarySelected: true
                )
                let grid = allowsGridDelete(sidebarFocused: sidebarFocused, gridHasFocus: gridFocused)
                XCTAssertFalse(itinerary && grid, "sidebar=\(sidebarFocused) grid=\(gridFocused)")
            }
        }
    }
}
