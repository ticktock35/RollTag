import SQLite3
import XCTest
@testable import RollTag

/// Writing and undoing AI results in a temporary warehouse.
final class AIBatchTests: XCTestCase {
    private var root: URL!
    private var db: WarehouseDatabase!
    private let id = UUID()
    private let warehouseID = UUID()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("rolltag-batch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        db = try WarehouseDatabase(rootURL: root, warehouseID: warehouseID)
        try insert(id, tags: [
            .user(category: "custom", value: "奶奶家"), .ai(category: "custom", value: "舊的"),
            .ai(category: "custom", value: "海"), TagAssignment(category: "place", value: "street", source: "path"),
        ])
    }

    override func tearDown() {
        db = nil
        try? FileManager.default.removeItem(at: root)
    }

    private func insert(_ id: UUID, tags: [TagAssignment]) throws {
        try db.insert(snapshot(id, tags: tags))
    }

    private func snapshot(_ id: UUID, tags: [TagAssignment], path: String? = nil) -> FootageSnapshot {
        FootageSnapshot(
            id: id, relativePath: path ?? "\(id).jpg", filename: "\(id).jpg", size: 1, mtime: 1,
            contentHash: id.uuidString, phash: nil, status: .available, tags: tags, userNotes: "note", parentID: nil,
            duration: nil, width: 1, height: 1, capturedAt: nil, needsReanalysis: false
        )
    }

    private func description(_ text: String, model: String = "qwen3-vl-4b-4bit") -> AIDescription {
        AIDescription(zh: text, en: text + "!", model: model, promptVersion: 1, createdAt: Date(timeIntervalSince1970: 1000))
    }

    private func tags(_ id: UUID? = nil) throws -> Set<String> {
        let item = try XCTUnwrap(db.allFootage().first { $0.id == id ?? self.id })
        return Set(item.tags.map { "\($0.source):\($0.value)" })
    }

    private func execute(_ sql: String) throws {
        var other: OpaquePointer?
        XCTAssertEqual(sqlite3_open(db.databaseURL.path, &other), SQLITE_OK)
        defer { sqlite3_close(other) }
        XCTAssertEqual(sqlite3_exec(other, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(other)))
    }

    private let old: Set<String> = ["user:奶奶家", "ai:舊的", "ai:海", "path:street"]

    func testOnlyAITagsAreReplaced() throws {
        try db.applyAIResult(
            [.ai(category: "custom", value: "雪"), .ai(category: "custom", value: "奶奶家"), .ai(category: "custom", value: "海")],
            description: description("雪地"), to: id, batch: AIBatch(model: "m")
        )
        XCTAssertEqual(try tags(), ["user:奶奶家", "path:street", "ai:雪", "ai:海"])
        let item = try XCTUnwrap(db.allFootage().first)
        XCTAssertEqual(item.aiDescription, description("雪地"))
        XCTAssertEqual(item.userNotes, "note")
        // Neither a scan nor a rename loses the description.
        try db.update(snapshot(id, tags: item.tags, path: "new/name.jpg"))
        XCTAssertEqual(try db.allFootage().first?.aiDescription, description("雪地"))
    }

    func testAFailedWriteChangesNothing() throws {
        try execute("CREATE TRIGGER no BEFORE INSERT ON ai_descriptions BEGIN SELECT RAISE(ABORT, 'no'); END;")
        XCTAssertThrowsError(try db.applyAIResult(
            [.ai(category: "custom", value: "雪")], description: description("雪地"), to: id, batch: AIBatch(model: "m")
        ))
        XCTAssertEqual(try tags(), old)
        XCTAssertNil(try db.latestAIBatch())
        XCTAssertNil(try db.allFootage().first?.aiDescription)
        // And the connection still works.
        try execute("DROP TRIGGER no;")
        try db.applyAIResult([.ai(category: "custom", value: "雪")], to: id, batch: AIBatch(model: "m"))
        XCTAssertTrue(try tags().contains("ai:雪"))
    }

    func testAFailedUndoChangesNothing() throws {
        let batch = AIBatch(model: "m")
        try db.applyAIResult([.ai(category: "custom", value: "雪")], description: description("雪地"), to: id, batch: batch)
        try execute("CREATE TRIGGER no BEFORE UPDATE ON ai_batches BEGIN SELECT RAISE(ABORT, 'no'); END;")
        XCTAssertThrowsError(try db.undoAIBatch(batch.id))
        XCTAssertEqual(try tags(), ["user:奶奶家", "path:street", "ai:雪"])
        XCTAssertEqual(try db.latestAIBatch()?.id, batch.id)
    }

    func testDeletedItemIsReported() {
        XCTAssertThrowsError(try db.applyAIResult([], to: UUID(), batch: AIBatch(model: "m")))
    }

    func testUndoPutsEverythingBack() throws {
        let other = UUID()
        try insert(other, tags: [])
        let first = AIBatch(model: "a", createdAt: Date(timeIntervalSince1970: 1))
        let second = AIBatch(model: "b", createdAt: Date(timeIntervalSince1970: 2))
        try db.applyAIResult([.ai(category: "custom", value: "一")], description: description("一"), to: id, batch: first)
        for item in [id, other] {
            try db.applyAIResult([.ai(category: "custom", value: "二")], description: description("二", model: "b"), to: item, batch: second)
        }
        XCTAssertEqual(try db.latestAIBatch()?.itemCount, 2)
        XCTAssertEqual(try db.latestAIBatch()?.model, "b")

        XCTAssertEqual(try db.undoAIBatch(second.id), 2)
        XCTAssertEqual(try tags(), ["user:奶奶家", "path:street", "ai:一"])
        XCTAssertEqual(try tags(other), [])
        XCTAssertEqual(try db.allFootage().first { $0.id == id }?.aiDescription, description("一"))
        XCTAssertNil(try db.allFootage().first { $0.id == other }?.aiDescription)

        XCTAssertEqual(try db.latestAIBatch()?.id, first.id)
        XCTAssertEqual(try db.undoAIBatch(first.id), 1)
        XCTAssertEqual(try tags(), old)
        XCTAssertNil(try db.latestAIBatch())
        XCTAssertEqual(try db.undoAIBatch(first.id), 0, "a second time does nothing")
        XCTAssertEqual(try tags(), old)
    }

    /// Whatever the user changed by hand after the batch wins.
    func testUndoKeepsLaterManualChanges() throws {
        let batch = AIBatch(model: "m")
        try db.applyAIResult(
            [.ai(category: "custom", value: "雪"), .ai(category: "custom", value: "山")], to: id, batch: batch
        )
        try db.addTags([.user(category: "custom", value: "冬天")], to: [id])
        try db.addTags([.user(category: "custom", value: "雪")], to: [id])
        try db.removeTags([.user(category: "custom", value: "奶奶家")], from: [id])
        try db.undoAIBatch(batch.id)
        XCTAssertEqual(try tags(), ["user:冬天", "user:雪", "path:street", "ai:舊的", "ai:海"])
    }

    // MARK: - A scan in between

    /// The plan of a scan that found every known file changed on disk.
    private func scanPlan() throws -> ReconcileOutcome {
        let known = try db.allFootage().map { $0.snapshot() }
        return ReconcileService.plan(
            existing: known, disk: known.map { DiskEntry(relativePath: $0.relativePath, size: 2, mtime: 2) }, hashOf: { $0 }
        )
    }

    /// A scan reads the tags, works for minutes, then writes. What was written in between stays.
    func testScanKeepsWhatWasWrittenMeanwhile() throws {
        let untouched = UUID()
        try insert(untouched, tags: [.user(category: "custom", value: "船"), .ai(category: "custom", value: "港口")])
        let plan = try scanPlan()

        try db.applyAIResult(
            [.ai(category: "custom", value: "雪")], description: description("雪地"), to: id, batch: AIBatch(model: "m")
        )
        try db.addTags([.user(category: "custom", value: "冬天")], to: [id])
        try db.removeTags([.user(category: "custom", value: "奶奶家")], from: [id])
        try db.updateNotes(id: id, notes: "new note")
        var place = MediaMetadataSnapshot()
        (place.latitude, place.longitude, place.gpsSource) = (1.5, 2.5, .user)
        try db.updateCaptureMetadata(id: id, capture: place)

        try db.apply(outcome: plan)
        XCTAssertEqual(try tags(), ["ai:雪", "user:冬天", "path:street"])
        XCTAssertEqual(try tags(untouched), ["user:船", "ai:港口"])
        let item = try XCTUnwrap(db.allFootage().first { $0.id == id })
        XCTAssertEqual(item.userNotes, "new note")
        XCTAssertEqual(item.latitude, 1.5)
        XCTAssertEqual(item.aiDescription, description("雪地"))
        // And the scan did its own part.
        XCTAssertEqual([item.size, item.mtime], [2, 2])
        XCTAssertEqual(item.contentHash, item.relativePath)
    }

    func testScanAndAIResultsAtTheSameTime() throws {
        let items = (0..<40).map { _ in UUID() }
        for item in items { try insert(item, tags: [.user(category: "custom", value: "我的")]) }
        let plan = try scanPlan()
        let database = db!
        let lock = NSLock()
        var errors: [String] = []
        DispatchQueue.concurrentPerform(iterations: 2) { worker in
            for item in items {
                do {
                    if worker == 0 {
                        try database.apply(outcome: plan)
                    } else {
                        try database.applyAIResult(
                            [.ai(category: "custom", value: "雪")], description: description("雪地"), to: item,
                            batch: AIBatch(model: "m")
                        )
                    }
                } catch {
                    lock.withLock { errors.append("\(error)") }
                }
            }
        }
        XCTAssertEqual(errors, [])
        for item in items { XCTAssertEqual(try tags(item), ["user:我的", "ai:雪"]) }
    }

    // MARK: - Tagged again by something else

    /// Apple Vision and the cloud write no description: the one that is there no longer goes with the tags.
    func testARunWithoutADescriptionRemovesTheOldOne() throws {
        try db.applyAIResult([.ai(category: "custom", value: "雪")], description: description("雪地"), to: id, batch: AIBatch(model: "m"))
        try db.removeTags([.ai(category: "custom", value: "雪")], from: [id])
        try db.addTags([.user(category: "custom", value: "冬天")], to: [id])
        XCTAssertNotNil(try db.allFootage().first?.aiDescription, "changes by hand do not count")

        let vision = AIBatch(model: "vision")
        try db.applyAIResult([.ai(category: "custom", value: "outdoor")], to: id, batch: vision)
        XCTAssertNil(try db.allFootage().first?.aiDescription)
        try db.undoAIBatch(vision.id)
        XCTAssertEqual(try db.allFootage().first?.aiDescription, description("雪地"))
    }

    /// The folder was moved away while the database was open: SQLite would go on writing to it wherever it is now.
    func testNothingIsWrittenToAWarehouseThatMovedAway() throws {
        let plan = try scanPlan()
        let away = root.appendingPathExtension("away")
        defer { try? FileManager.default.removeItem(at: away) }
        try FileManager.default.moveItem(at: root, to: away)
        XCTAssertThrowsError(try db.applyAIResult([.ai(category: "custom", value: "雪")], to: id, batch: AIBatch(model: "m")))
        XCTAssertThrowsError(try db.apply(outcome: plan))
        // Also with another folder in its place.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        XCTAssertThrowsError(try db.applyAIResult([.ai(category: "custom", value: "雪")], to: id, batch: AIBatch(model: "m"))) {
            XCTAssertTrue($0.localizedDescription.contains(root.path), $0.localizedDescription)
        }
        XCTAssertEqual(try tags(), old)

        try FileManager.default.removeItem(at: root)
        try FileManager.default.moveItem(at: away, to: root)
        try db.applyAIResult([.ai(category: "custom", value: "雪")], to: id, batch: AIBatch(model: "m"))
        XCTAssertTrue(try tags().contains("ai:雪"), "back again")
    }

    /// The column stays and holds an empty text, so an earlier version of RollTag reads the row too.
    func testDescriptionWithoutEnglishIsStoredAndUndone() throws {
        let first = description("雪地")
        try db.applyAIResult([.ai(category: "custom", value: "雪")], description: first, to: id, batch: AIBatch(model: "m"))
        var second = description("雪山")
        (second.en, second.promptVersion) = ("", 2)
        let batch = AIBatch(model: "m")
        try db.applyAIResult([.ai(category: "custom", value: "山")], description: second, to: id, batch: batch)
        XCTAssertEqual(try db.allFootage().first?.aiDescription, second)
        try db.undoAIBatch(batch.id)
        XCTAssertEqual(try db.allFootage().first?.aiDescription, first)
    }

    func testWarehouseFromAnEarlierVersionGetsTheTables() throws {
        try execute("DROP TABLE ai_batch_tags; DROP TABLE ai_batch_items; DROP TABLE ai_batches; DROP TABLE ai_descriptions;")
        db = nil
        db = try WarehouseDatabase(rootURL: root, warehouseID: warehouseID)
        XCTAssertEqual(try tags(), old)
        try db.applyAIResult([.ai(category: "custom", value: "雪")], description: description("雪地"), to: id, batch: AIBatch(model: "m"))
        XCTAssertNotNil(try db.allFootage().first?.aiDescription)
    }
}
