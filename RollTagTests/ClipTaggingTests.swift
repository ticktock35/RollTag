import AppKit
import XCTest
@testable import RollTag

/// The whole run in the app model, on a temporary warehouse and home, with a stand-in for the model's answers.
@MainActor
final class ClipTaggingTests: XCTestCase {
    /// Answers in order; the last one repeats.
    private actor Script {
        enum Step { case text(String), slow(String), fail(Error), wait, run(@Sendable () throws -> String) }
        private var steps: [Step]
        private(set) var models: [String] = []
        init(_ steps: [Step]) { self.steps = steps }

        func answer(_ model: URL) async throws -> String {
            models.append(model.lastPathComponent)
            let step = steps.count > 1 ? steps.removeFirst() : steps[0]
            switch step {
            case .text(let text): return text
            case .slow(let text):
                try await Task.sleep(for: .milliseconds(300))
                return text
            case .fail(let error): throw error
            case .run(let body): return try body()
            case .wait:
                try await Task.sleep(for: .seconds(60))
                return ""
            }
        }
    }

    private struct EngineBroken: Error {}

    nonisolated private static func reply(_ zh: String, _ en: String) -> String {
        """
        {"caption_en":"\(en) there.","caption_zh":"那裡有\(zh)。","setting":"outdoor","tags_en":["\(en)"],"tags_zh":["\(zh)"]}
        """
    }

    private let fm = FileManager.default
    private var temp: URL!
    private var home: URL { temp.appendingPathComponent("home") }
    private var item: WarehousePreference!
    private var ids: [UUID] = []

    override func setUp() async throws {
        temp = URL(fileURLWithPath: LocalModelPath.resolved(fm.temporaryDirectory.path))
            .appendingPathComponent("rolltag-clips-\(UUID().uuidString)")
        let root = temp.appendingPathComponent("warehouse")
        try fm.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        for scheme in [LocalAIScheme.qwen4B, .qwen2B] {
            let spec = try XCTUnwrap(LocalAIStore.spec(for: scheme))
            let folder = home.appendingPathComponent("rolltag/models").appendingPathComponent(spec.folderName)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            for file in try XCTUnwrap(spec.download).files {
                let path = folder.appendingPathComponent(file.path).path
                fm.createFile(atPath: path, contents: nil)
                XCTAssertEqual(truncate(path, off_t(file.bytes)), 0)     // the right size, but no space used
            }
        }
        try knowPlace()
        item = WarehousePreference(id: UUID(), name: "W", path: root.path)
        let db = try WarehouseDatabase(rootURL: root, warehouseID: item.id)
        let image = NSImage(size: NSSize(width: 64, height: 64))
        image.lockFocus()
        NSColor.blue.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 64, height: 64)).fill()
        image.unlockFocus()
        let png = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation))?.representation(using: .png, properties: [:]))
        ids = []
        for path in ["1.png", "2.png", "sub/3.png", "sub/4.png"] {
            try png.write(to: root.appendingPathComponent(path))
            let id = UUID()
            ids.append(id)
            try db.insert(FootageSnapshot(
                id: id, relativePath: path, filename: (path as NSString).lastPathComponent, size: Int64(png.count), mtime: 1,
                contentHash: path, phash: nil, status: .available,
                tags: [.user(category: "custom", value: "我的"), .ai(category: "custom", value: "舊的")],
                userNotes: "", parentID: nil, duration: nil, width: 64, height: 64, capturedAt: nil, needsReanalysis: false,
                capturedAtHasTimeZone: true, latitude: path == "2.png" ? 65.7 : nil,
                longitude: path == "2.png" ? 24.6 : nil, gpsSource: nil
            ))
        }
    }

    override func tearDown() async throws { try? fm.removeItem(at: temp) }

    private func appModel(_ script: Script) -> AppModel {
        let model = AppModel(
            store: PreferenceStore(homeDirectory: home),
            catalog: TagCatalog(categories: []),
            clipAnswer: { _, _, folder in try await script.answer(folder) }
        )
        model.preference.warehouses = [item]
        model.refreshLocalAIModels()
        model.refreshOnlineState()
        model.reloadFootage()
        return model
    }

    /// Without the place names.
    private func values(_ model: AppModel, _ index: Int) -> Set<String> {
        Set(model.footage(id: ids[index])?.tags.filter { $0.category == "custom" && $0.source != "path" }.map(\.value) ?? [])
    }

    private func plan(_ model: AppModel, _ wanted: [UUID]? = nil) async throws -> ClipTaggingPlan {
        await model.tagWithAI(ids: wanted ?? ids, requireConfirmation: false)
        let plan = try XCTUnwrap(model.clipPlan, model.statusMessage)
        model.clipPlan = nil
        return plan
    }

    private func wait(_ what: String, until condition: () async -> Bool) async throws {
        for _ in 0..<500 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("timed out: \(what)")
    }

    func testRunWritesThenUndoPutsEverythingBack() async throws {
        let script = Script([.text(Self.reply("雪", "snow"))])
        let model = appModel(script)
        XCTAssertEqual(model.preference.ai.localAIScheme, .qwen4B)
        let plan = try await plan(model)
        XCTAssertEqual(plan.clips.count, 4)
        XCTAssertEqual(plan.doneCount, 0)
        XCTAssertNil(plan.estimate(retag: false), "nothing measured yet")

        await model.runClipTagging(plan, retag: false)
        let summary = try XCTUnwrap(model.clipSummary)
        XCTAssertEqual([summary.done, summary.failures.count, summary.left], [4, 0, 0])
        XCTAssertFalse(model.isBusy)
        XCTAssertNil(model.clipRun)
        for index in ids.indices {
            XCTAssertEqual(values(model, index), ["我的", "雪", "snow"])
            XCTAssertEqual(model.footage(id: ids[index])?.aiDescription?.zh, "那裡有雪。")
            XCTAssertEqual(model.footage(id: ids[index])?.aiDescription?.model, "qwen3-vl-4b-4bit")
        }
        XCTAssertNotNil(try PreferenceStore(homeDirectory: home).load().ai.clipSpeed(of: "qwen3-vl-4b-4bit")?.photo)

        XCTAssertEqual(model.latestAIBatch?.itemCount, 4)
        model.requestUndoAIBatch()
        model.undoAIBatch(try XCTUnwrap(model.pendingBatchUndo))
        for index in ids.indices {
            XCTAssertEqual(values(model, index), ["我的", "舊的"])
            XCTAssertNil(model.footage(id: ids[index])?.aiDescription)
        }
        XCTAssertFalse(model.canUndoAIBatch)
    }

    /// Clips finished before the prompt changed stay finished. 「重新打 tag」 does them again, undoing brings them back.
    func testItemsFromTheFirstPromptStayDone() async throws {
        let first = AIDescription(
            zh: "舊描述。", en: "Old description.", model: "qwen3-vl-4b-4bit", promptVersion: 1, createdAt: Date(timeIntervalSince1970: 1000)
        )
        let script = Script([.text(#"{"caption_zh":"一位女士在防波堤上。","setting":"outdoor","tags_zh":["防波堤","女士","某種怪東西"]}"#)])
        let model = appModel(script)
        for id in ids.prefix(3) {
            try model.databases[item.id]?.applyAIResult(
                [.ai(category: "custom", value: "舊的")], description: first, to: id, batch: AIBatch(model: first.model)
            )
        }
        model.reloadFootage()
        XCTAssertGreaterThan(ClipPrompt.version, 1)
        let plan = try await plan(model)
        XCTAssertEqual(plan.doneCount, 3)
        await model.runClipTagging(plan, retag: false)
        let asked = await script.models.count
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(model.footage(id: ids[0])?.aiDescription, first)
        let new = try XCTUnwrap(model.footage(id: ids[3])?.aiDescription)
        XCTAssertEqual([new.zh, new.en, "\(new.promptVersion)"], ["一個人在防波堤上。", "", "\(ClipPrompt.version)"])
        XCTAssertEqual(values(model, 3), ["我的", "防波堤", "breakwater", "人", "person", "某種怪東西"])

        let again = try await self.plan(model, [ids[0]])
        await model.runClipTagging(again, retag: true)
        XCTAssertEqual(model.footage(id: ids[0])?.aiDescription?.promptVersion, ClipPrompt.version)
        model.undoAIBatch(try XCTUnwrap(model.latestAIBatch))
        XCTAssertEqual(model.footage(id: ids[0])?.aiDescription, first)
        XCTAssertEqual(values(model, 0), ["我的", "舊的"])
    }

    /// Done by either model counts, also after a restart. 「重新打 tag」 does them again.
    func testFinishedItemsAreSkippedUnlessAskedFor() async throws {
        var model = appModel(Script([.text(Self.reply("雪", "snow"))]))
        await model.runClipTagging(try await plan(model, [ids[0]]), retag: false)

        let script = Script([.text(Self.reply("山", "mountain"))])
        model = appModel(script)
        model.updateLocalAIScheme(.qwen2B)
        let plan = try await plan(model)
        XCTAssertEqual(plan.scheme, .qwen2B)
        XCTAssertEqual(plan.doneCount, 1)
        XCTAssertEqual(plan.clips(retag: true).count, 4)
        await model.runClipTagging(plan, retag: false)
        XCTAssertEqual(values(model, 0), ["我的", "雪", "snow"])
        XCTAssertEqual(values(model, 1), ["我的", "山", "mountain"])
        XCTAssertEqual(model.footage(id: ids[1])?.aiDescription?.model, "qwen3-vl-2b-4bit")
        let used = await script.models
        XCTAssertEqual(used, Array(repeating: "qwen3-vl-2b-4bit", count: 3))

        let again = try await self.plan(model, [ids[0]])
        XCTAssertTrue(again.clips(retag: false).isEmpty)
        await model.runClipTagging(again, retag: true)
        XCTAssertEqual(values(model, 0), ["我的", "山", "mountain"])
    }

    /// No tags, no Apple Vision, no cloud; the others go on.
    func testUnusableAnswerFailsOnlyThatItem() async throws {
        let model = appModel(Script([.text("{"), .text("still not"), .text(Self.reply("雪", "snow"))]))
        model.preference.ai.geminiApiKey = "not-a-real-key"
        await model.runClipTagging(try await plan(model), retag: false)
        let summary = try XCTUnwrap(model.clipSummary)
        XCTAssertEqual([summary.done, summary.failures.count, summary.left], [3, 1, 0])
        XCTAssertNil(summary.problem)
        XCTAssertEqual(summary.failures[0].reason, String(localized: "clip.error.unusableAnswer"))
        XCTAssertEqual(ids.indices.filter { values(model, $0) == ["我的", "舊的"] }.count, 1)
        let left = try await plan(model)
        XCTAssertEqual(left.clips(retag: false).count, 1, "the failed one is still to do")
    }

    func testBrokenEngineStopsTheRun() async throws {
        let model = appModel(Script([.fail(EngineBroken())]))
        await model.runClipTagging(try await plan(model), retag: false)
        let summary = try XCTUnwrap(model.clipSummary)
        XCTAssertEqual([summary.done, summary.failures.count, summary.left], [0, 3, 1])
        XCTAssertNotNil(summary.problem)
        XCTAssertFalse(model.isBusy)
    }

    /// The warehouse folder is deleted, moved, or replaced by another one without any disk being taken out.
    func testWarehouseThatDisappearsStopsTheRun() async throws {
        let changes: [@Sendable (URL, URL) throws -> Void] = [
            { root, away in try FileManager.default.moveItem(at: root, to: away) },
            { root, away in
                try FileManager.default.moveItem(at: root, to: away)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            },
            { root, _ in try FileManager.default.removeItem(at: root) },
        ]
        for (index, change) in changes.enumerated() {
            if index > 0 {
                try await tearDown()
                try await setUp()
            }
            try await checkRunWithout(change)
        }
    }

    private func checkRunWithout(_ change: @escaping @Sendable (URL, URL) throws -> Void) async throws {
        let (root, away) = (item.url, temp.appendingPathComponent("elsewhere"))
        let text = Self.reply("雪", "snow")
        let script = Script([.text(text), .run { try change(root, away); return text }])
        let model = appModel(script)
        await model.runClipTagging(try await plan(model), retag: false)
        let summary = try XCTUnwrap(model.clipSummary)
        XCTAssertEqual([summary.done, summary.failures.count, summary.left], [1, 0, 3], "\(summary.failures)")
        XCTAssertTrue(summary.problem?.contains(root.path) == true, summary.problem ?? "no problem")
        let asked = await script.models.count
        XCTAssertEqual(asked, 2, "nothing after it is tried")
        XCTAssertFalse(model.isBusy)
        guard fm.fileExists(atPath: away.path) else { return }
        let moved = try WarehouseDatabase(rootURL: away, warehouseID: item.id).allFootage()
        XCTAssertEqual(moved.filter { $0.aiDescription != nil }.count, 1)
        XCTAssertEqual(moved.filter { $0.tags.contains { $0.value == "舊的" } }.count, 3)
    }

    /// One bad file is that file's failure, in words.
    func testUnreadableFileIsAFailureInWords() async throws {
        try Data("not a picture".utf8).write(to: item.url.appendingPathComponent("1.png"))
        let model = appModel(Script([.text(Self.reply("雪", "snow"))]))
        await model.runClipTagging(try await plan(model), retag: false)
        let summary = try XCTUnwrap(model.clipSummary)
        XCTAssertEqual([summary.done, summary.failures.count, summary.left], [3, 1, 0])
        XCTAssertNil(summary.problem)
        XCTAssertEqual(summary.failures.map(\.reason), [String(localized: "ai.noFrames")])
    }

    /// Tagged again by Apple Vision, a clip is to be done again. Edits by hand, and taking Apple Vision's back, are not that.
    func testDoneMeansTheTagsAreStillQwens() async throws {
        let model = appModel(Script([.text(Self.reply("雪", "snow"))]))
        await model.runClipTagging(try await plan(model, [ids[0]]), retag: false)
        model.selectedIDs = [ids[0]]
        try model.databases[item.id]?.removeTags([.ai(category: "custom", value: "雪")], from: [ids[0]])
        try model.databases[item.id]?.addTags([.user(category: "custom", value: "冬天")], to: [ids[0]])
        model.reloadFootage()
        var again = try await plan(model, [ids[0]])
        XCTAssertEqual(again.doneCount, 1)

        await model.tagWithAI(ids: [ids[0]], overrideScheme: .appleVision)
        XCTAssertTrue(model.pendingAIConfirmation, model.statusMessage)
        XCTAssertNil(model.footage(id: ids[0])?.aiDescription)
        model.cancelAITagging()
        again = try await plan(model, [ids[0]])
        XCTAssertEqual(again.doneCount, 1)

        await model.tagWithAI(ids: [ids[0]], requireConfirmation: false, overrideScheme: .appleVision)
        again = try await plan(model, [ids[0]])
        XCTAssertEqual(again.doneCount, 0)
    }

    func testStopCancelsTheItemUnderWayAndTheRestCanBeResumed() async throws {
        let script = Script([.text(Self.reply("雪", "snow")), .wait])
        let model = appModel(script)
        let plan = try await plan(model)
        let run = Task { await model.runClipTagging(plan, retag: false) }
        try await wait("second item") { await script.models.count == 2 }
        XCTAssertTrue(model.showsAIStopButton)
        model.updateLocalAIScheme(.qwen2B)
        XCTAssertEqual(model.preference.ai.localAIScheme, .qwen4B, "not while a run is going")
        let stopped = Date()
        model.stopAITagging()
        await run.value
        XCTAssertLessThan(Date().timeIntervalSince(stopped), 5)
        let summary = try XCTUnwrap(model.clipSummary)
        XCTAssertEqual([summary.done, summary.failures.count, summary.left], [1, 0, 3])
        let rest = try await self.plan(appModel(Script([.wait])))
        XCTAssertEqual(rest.clips(retag: false).count, 3)
    }

    func testPauseFinishesTheItemThenWaits() async throws {
        let script = Script([.slow(Self.reply("雪", "snow"))])
        let model = appModel(script)
        let plan = try await plan(model)
        let run = Task { await model.runClipTagging(plan, retag: false) }
        try await wait("start") { await script.models.count == 1 }
        model.toggleClipPause()
        try await Task.sleep(for: .milliseconds(1200))
        let whilePaused = await script.models.count
        XCTAssertEqual(whilePaused, 1)
        XCTAssertEqual(model.clipRun?.remaining.count, 3, "the one under way was finished")
        XCTAssertTrue(model.isBusy)
        model.toggleClipPause()
        await run.value
        XCTAssertEqual(model.clipSummary?.done, 4)
    }

    /// A place already looked up, so no test asks Apple's service.
    private func knowPlace() throws {
        var cache = GeocodeCache()
        cache.remember(latitude: 65.7, longitude: 24.6, label: "Kemi, Lapland, Finland")
        try JSONEncoder().encode(cache).write(to: home.appendingPathComponent("rolltag/geocode-cache.json"))
    }

    private func placeTags(_ model: AppModel) -> Set<String> {
        Set(model.footage(id: ids[1])?.tags.filter { $0.source == "path" }.map { $0.value.lowercased() } ?? [])
    }

    /// Place names from GPS are written as before; undoing takes back what the batch wrote.
    func testPlaceNamesAreWrittenWithTheResult() async throws {
        let model = appModel(Script([.text(Self.reply("雪", "snow"))]))
        await model.runClipTagging(try await plan(model, [ids[1]]), retag: false)
        XCTAssertTrue(placeTags(model).contains("kemi"), "\(placeTags(model))")
        XCTAssertTrue(values(model, 1).isSuperset(of: ["我的", "雪", "snow"]))
        model.undoAIBatch(try XCTUnwrap(model.latestAIBatch))
        XCTAssertEqual(values(model, 1), ["我的", "舊的"])
    }

    /// Apple Vision still asks to confirm. Cancelling restores the AI tags and keeps the place name.
    func testCancellingAppleVisionRestoresTheEarlierTags() async throws {
        let model = appModel(Script([.wait]))
        model.updateLocalAIScheme(.appleVision)
        await model.tagWithAI(ids: [ids[1]])
        XCTAssertNil(model.clipPlan)
        XCTAssertTrue(model.pendingAIConfirmation, model.statusMessage)
        XCTAssertFalse(values(model, 1).contains("舊的"))
        model.cancelAITagging()
        XCTAssertTrue(values(model, 1).isSuperset(of: ["我的", "舊的"]))
        XCTAssertTrue(placeTags(model).contains("kemi"), "\(placeTags(model))")
        XCTAssertFalse(model.footage(id: ids[1])!.tags.contains { $0.source == "ai" && $0.value != "舊的" })
    }

    func testAFolderIsPlannedWithItsSubfolders() async throws {
        let model = appModel(Script([.wait]))
        model.tagFolderWithAI(warehouseID: item.id, folder: "sub")
        try await wait("plan") { model.clipPlan != nil }
        XCTAssertEqual(Set(model.clipPlan?.clips.map(\.id) ?? []), Set(ids[2...]))
    }

    /// 4B missing: ask, and never quietly use 2B.
    func testMissingModelAsksInsteadOfUsingTheOther() async throws {
        try fm.removeItem(at: home.appendingPathComponent("rolltag/models/qwen3-vl-4b-4bit"))
        let model = appModel(Script([.wait]))
        await model.tagWithAI(ids: ids)
        XCTAssertNil(model.clipPlan)
        XCTAssertEqual(model.missingLocalModelPrompt?.scheme, .qwen4B)
        XCTAssertTrue(model.localAIModels.isInstalled(.qwen2B))
    }
}
