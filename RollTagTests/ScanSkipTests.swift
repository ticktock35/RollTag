import XCTest
@testable import RollTag

final class ScanSkipTests: XCTestCase {
    func testSafeSaveFolderNamesAreSkipped() {
        // The real leftover that showed up as a false duplicate.
        XCTAssertTrue(ScanSkip.isTemporarySaveFolder("DJI_20260908130638_0006_D.MP4.sb-1782638e-GrL5m8"))
        XCTAssertTrue(ScanSkip.isTemporarySaveFolder("clip.mov.sb-ABCDEF01-a1B2c3"))
        XCTAssertTrue(ScanSkip.isTemporarySaveFolder("稚內.sb-00ff00ff-zzzzzz"))
        XCTAssertTrue(ScanSkip.isTemporarySaveFolder("(A Document Being Saved By Final Cut Pro)"))
        XCTAssertTrue(ScanSkip.isTemporarySaveFolder("(A Document Being Saved By TextEdit 2)"))
        XCTAssertTrue(ScanSkip.isTemporarySaveFolder(".TemporaryItems"))
    }

    func testOrdinaryFolderNamesAreScanned() {
        for name in [
            "my.sb-trip",
            "cafe.sb-cafe-trip",
            "FLIP",
            "9:8 稚內 宗谷岬",
            ".sb-1782638e-GrL5m8",                       // nothing before .sb-
            "clip.sb-1782638e-GrL5m8-extra",             // trailing text
            "clip.sb-1782638g-GrL5m8",                   // g is not hex
            "clip.sb-178263-GrL5m8",                     // hex too short
            "clip.sb-1782638e-GrL5",                     // random part too short
            "clip.sb-1782638e-GrL5m8x",                  // random part too long
            "clip.SB-1782638e-GrL5m8",
            "A Document Being Saved By Final Cut Pro",   // no parentheses
            "(A Document Being Saved By )",
            "TemporaryItems",
            "clip.mov.sb-1782638e-GrL5m8\n",             // trailing newline
            "(A Document Being Saved By Final Cut Pro)\n",
        ] {
            XCTAssertFalse(ScanSkip.isTemporarySaveFolder(name), name)
        }
    }

    func testScanSkipsSafeSaveFolderButKeepsLookalikes() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("rolltag-scanskip-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let flip = root.appendingPathComponent("9:8 稚內 宗谷岬/FLIP")
        let temp = flip.appendingPathComponent("DJI_20260908130638_0006_D.MP4.sb-1782638e-GrL5m8")
        let saving = root.appendingPathComponent("(A Document Being Saved By Final Cut Pro)")
        let lookalike = root.appendingPathComponent("my.sb-trip")
        for folder in [temp, saving, lookalike] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("x".utf8).write(to: flip.appendingPathComponent("DJI_20260908130638_0006_D.MP4"))
        try Data("x".utf8).write(to: temp.appendingPathComponent("DJI_20260908130638_0006_D.mp4"))
        try Data("x".utf8).write(to: saving.appendingPathComponent("export.mov"))
        try Data("x".utf8).write(to: lookalike.appendingPathComponent("beach.mov"))

        // Temp dirs sit behind the /var -> /private/var link, so relative paths come back as bare filenames here;
        // the temp copy is named `.mp4` (lower case) and the real clip `.MP4`, so filenames tell them apart.
        let names = Set(ReconcileService.scanDisk(root: root).map(\.filename))
        XCTAssertEqual(names, ["DJI_20260908130638_0006_D.MP4", "beach.mov"])
    }

    /// Records indexed before the rule: the temp copy is no longer on the scanned list, so the normal pass marks
    /// it missing (tags kept, file untouched) and the false duplicate is gone.
    func testExistingSafeSaveRecordBecomesMissingAndStopsBeingADuplicate() {
        let real = "9:8 稚內 宗谷岬/FLIP/DJI_20260908130638_0006_D.MP4"
        let temp = "9:8 稚內 宗谷岬/FLIP/DJI_20260908130638_0006_D.MP4.sb-1782638e-GrL5m8/DJI_20260908130638_0006_D.mp4"
        let existing = [snapshot(id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA", path: real),
                        snapshot(id: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB", path: temp)]
        let outcome = ReconcileService.plan(
            existing: existing,
            disk: [DiskEntry(relativePath: real, size: 100, mtime: 10)]
        ) { _ in "same" }
        XCTAssertEqual(outcome.duplicateHashes, [])
        let byPath = Dictionary(uniqueKeysWithValues: outcome.records.map { ($0.relativePath, $0) })
        XCTAssertEqual(byPath[real]?.status, .available)
        XCTAssertEqual(byPath[temp]?.status, .missing)
        XCTAssertEqual(outcome.records.count, 2)
    }

    private func snapshot(id: String, path: String) -> FootageSnapshot {
        FootageSnapshot(
            id: UUID(uuidString: id)!,
            relativePath: path,
            filename: (path as NSString).lastPathComponent,
            size: 100,
            mtime: 10,
            contentHash: "same",
            phash: nil,
            status: .available,
            tags: [],
            userNotes: "",
            parentID: nil,
            duration: 1,
            width: 1920,
            height: 1080,
            capturedAt: nil,
            needsReanalysis: false
        )
    }
}
