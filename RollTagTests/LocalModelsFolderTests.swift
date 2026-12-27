import AppKit
import CryptoKit
import XCTest
@testable import RollTag

/// Everything here lives in a temporary directory, with `Volumes` standing in for `/Volumes`.
final class LocalModelsFolderTests: XCTestCase {
    /// Which pretend disks are connected.
    private final class Disks: @unchecked Sendable {
        private let lock = NSLock()
        private var names: Set<String> = []
        func set(_ name: String, connected: Bool) {
            lock.withLock { _ = connected ? names.insert(name).inserted : names.remove(name) != nil }
        }
        func has(_ name: String) -> Bool { lock.withLock { names.contains(name) } }
    }

    private let fm = FileManager.default
    private var temp: URL!
    private var disks: Disks!
    private var userHome: URL { temp.appendingPathComponent("home") }
    private var home: URL { userHome.appendingPathComponent("rolltag") }
    private var defaultRoot: URL { home.appendingPathComponent("models") }
    private var volumes: LocalModelVolumes {
        var volumes = LocalModelVolumes(volumesFolder: temp.appendingPathComponent("Volumes").path) { [disks] path in
            disks!.has((path as NSString).lastPathComponent)
        }
        // One share mounted twice: other inodes, same files. The test's two folders are plain copies.
        if shareMountedTwice { volumes.isSameByProbe = { _, _ in true } }
        return volumes
    }
    private var shareMountedTwice = false

    override func setUpWithError() throws {
        temp = URL(fileURLWithPath: LocalModelPath.resolved(fm.temporaryDirectory.path))
            .appendingPathComponent("rolltag-models-\(UUID().uuidString)")
        disks = Disks()
        shareMountedTwice = false
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try fm.createDirectory(at: disk("SSD"), withIntermediateDirectories: true)
        disks.set("SSD", connected: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: temp)
    }

    private func disk(_ name: String) -> URL { temp.appendingPathComponent("Volumes/\(name)") }

    private func unplug(_ name: String = "SSD") throws {
        disks.set(name, connected: false)
        try fm.moveItem(at: disk(name), to: temp.appendingPathComponent("unplugged-\(name)"))
    }

    private func plugIn(_ name: String = "SSD") throws {
        try fm.moveItem(at: temp.appendingPathComponent("unplugged-\(name)"), to: disk(name))
        disks.set(name, connected: true)
    }

    private func store(_ customPath: String? = nil) -> LocalAIStore {
        LocalAIStore(home: home, customPath: customPath, volumes: volumes)
    }

    @discardableResult
    private func write(_ url: URL, _ byte: UInt8 = 0xAA, count: Int = 1_200_000) throws -> Data {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(repeating: byte, count: count)
        try data.write(to: url)
        return data
    }

    private func exists(_ url: URL) -> Bool { (try? fm.attributesOfItem(atPath: url.path)) != nil }

    /// Every path below a folder, so a test can say "nothing changed".
    private func tree(_ url: URL) -> [String] { ((try? fm.subpathsOfDirectory(atPath: url.path)) ?? []).sorted() }

    private func warehouse(_ url: URL, _ name: String = "北海道") -> WarehousePreference {
        WarehousePreference(id: UUID(), name: name, path: url.path, bookmark: nil)
    }

    private func assertThrows(
        _ expected: LocalModelsError, file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> Void
    ) {
        XCTAssertThrowsError(try body(), file: file, line: line) {
            XCTAssertEqual($0 as? LocalModelsError, expected, "\($0)", file: file, line: line)
        }
    }

    // MARK: - Location

    func testDefaultFolderAndSymlinkedDefault() throws {
        XCTAssertEqual(store().location(), .notCreated(defaultRoot))
        let target = disk("SSD").appendingPathComponent("RollTagModels")
        try write(target.appendingPathComponent("florence2/model.onnx"))
        try fm.createSymbolicLink(at: defaultRoot, withDestinationURL: target)
        XCTAssertEqual(store().location().url.path, target.path)
        XCTAssertTrue(store().isInstalled(scheme: .florence2Base))
        XCTAssertFalse(store().isInstalled(scheme: .ramPlus))
    }

    func testUnpluggedDiskIsNotTheSameAsNotDownloaded() throws {
        let target = disk("SSD").appendingPathComponent("RollTagModels")
        try write(target.appendingPathComponent("florence2/model.onnx"))
        try fm.createSymbolicLink(at: defaultRoot, withDestinationURL: target)
        try unplug()
        for store in [store(), store(target.path)] {
            XCTAssertEqual(store.location().missingDisk, "SSD")
            assertThrows(.diskMissing("SSD")) { _ = try store.prepareRoot() }
            assertThrows(.diskMissing("SSD")) { try store.delete(LocalAIStore.knownModels[0]) }
            assertThrows(.diskMissing("SSD")) { try store.requireInstalled(.florence2Base, notReady: "x") }
            XCTAssertTrue(store.movableModels().models.isEmpty)
        }
        XCTAssertFalse(exists(disk("SSD")), "the volume's path must not be made on the boot disk")

        try plugIn()
        XCTAssertTrue(store().isInstalled(scheme: .florence2Base))
    }

    func testLeftoverFolderAtTheVolumePathCountsAsUnplugged() throws {
        // macOS can leave a plain folder at /Volumes/X after a disk was pulled out.
        disks.set("SSD", connected: false)
        let path = disk("SSD").appendingPathComponent("RollTagModels").path
        XCTAssertEqual(store(path).location().missingDisk, "SSD")
        assertThrows(.diskMissing("SSD")) { _ = try store(path).prepareRoot() }
        XCTAssertEqual(tree(disk("SSD")), [])
    }

    func testLiveVolumeCheck() {
        let live = LocalModelVolumes.live
        XCTAssertEqual(live.missingDisk(for: "/Volumes/RollTag-No-Such-Disk/RollTagModels"), "RollTag-No-Such-Disk")
        XCTAssertNil(live.missingDisk(for: temp.path))
        XCTAssertNil(live.volumeRoot(of: "/Volumes"))
        XCTAssertEqual(live.volumeRoot(of: "/Volumes/X/a/b"), "/Volumes/X")
    }

    func testUnusableCustomPathMeansDefault() {
        XCTAssertNil(store("relative/models").customPath)
        XCTAssertNil(store("").customPath)
        XCTAssertEqual(store("relative/models").modelsRoot, defaultRoot)
    }

    func testPrepareRootMakesFolderOnConnectedDisk() throws {
        let path = disk("SSD").appendingPathComponent("a/RollTagModels").path
        XCTAssertEqual(try store(path).prepareRoot().path, path)
        XCTAssertTrue(exists(URL(fileURLWithPath: path)))
    }

    func testDeleteRemovesOnlyThatModel() throws {
        try write(defaultRoot.appendingPathComponent("florence2/model.onnx"))
        try write(defaultRoot.appendingPathComponent("ram_plus/model.onnx"))
        try write(defaultRoot.appendingPathComponent("qwen3-vl-2b-4bit/model.safetensors"), count: 10)
        try write(defaultRoot.appendingPathComponent("notes.txt"), count: 3)
        XCTAssertNil(try store().delete(XCTUnwrap(LocalAIStore.spec(for: .florence2Base))))
        XCTAssertEqual(tree(defaultRoot), [
            "notes.txt", "qwen3-vl-2b-4bit", "qwen3-vl-2b-4bit/model.safetensors", "ram_plus", "ram_plus/model.onnx",
        ])
    }

    private let multi = LocalModelSpec(folderName: "multi", requiredFiles: ["a.bin", "sub/deep/b.json"], minimumFileBytes: 0)

    func testDeleteKeepsTheUsersOwnFilesInAModelFolder() throws {
        let folder = defaultRoot.appendingPathComponent("multi")
        try write(folder.appendingPathComponent("a.bin"), count: 5)     // the second file never arrived
        for junk in [".DS_Store", "._a.bin", LocalAIStore.partialPrefix + "x", "sub/deep/.DS_Store"] {
            try write(folder.appendingPathComponent(junk), count: 1)
        }
        for own in ["my-notes.txt", "._my-notes.txt", "dataset/1.jpg", "dataset/.DS_Store"] {
            try write(folder.appendingPathComponent(own), count: 1)
        }
        XCTAssertEqual(try store().delete(multi), folder.path)
        XCTAssertEqual(tree(folder), ["._my-notes.txt", "dataset", "dataset/.DS_Store", "dataset/1.jpg", "my-notes.txt"])

        // An incomplete download is not installed, and still goes away completely.
        let florence = LocalAIStore.knownModels[0]
        try write(defaultRoot.appendingPathComponent("florence2/model.onnx"), count: 10)
        XCTAssertFalse(store().isInstalled(scheme: .florence2Base))
        XCTAssertNil(try store().delete(florence))
        XCTAssertFalse(exists(defaultRoot.appendingPathComponent("florence2")))
    }

    func testDeleteFollowsNoLinks() throws {
        let elsewhere = temp.appendingPathComponent("elsewhere")
        try write(elsewhere.appendingPathComponent("a.bin"), count: 5)
        try write(elsewhere.appendingPathComponent("deep/b.json"), count: 5)
        let before = tree(elsewhere)
        let folder = defaultRoot.appendingPathComponent("multi")

        try fm.createDirectory(at: defaultRoot, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: folder, withDestinationURL: elsewhere)
        assertThrows(.unsupportedItem(folder.path)) { try store().delete(multi) }

        try fm.removeItem(at: folder)
        try write(folder.appendingPathComponent("a.bin"), count: 5)
        let sub = folder.appendingPathComponent("sub")
        try fm.createSymbolicLink(at: sub, withDestinationURL: elsewhere)
        assertThrows(.unsupportedItem(sub.path)) { try store().delete(multi) }
        XCTAssertTrue(exists(folder.appendingPathComponent("a.bin")), "refused before anything is removed")
        XCTAssertEqual(tree(elsewhere), before)
    }

    @MainActor
    func testDeleteSaysWhenTheUsersFilesStay() throws {
        try write(defaultRoot.appendingPathComponent("florence2/model.onnx"))
        try write(defaultRoot.appendingPathComponent("florence2/my-notes.txt"), count: 3)
        let model = appModel()
        model.deleteLocalAIModel(.florence2Base)
        let folder = defaultRoot.appendingPathComponent("florence2")
        XCTAssertEqual(tree(folder), ["my-notes.txt"])
        XCTAssertEqual(
            model.statusMessage,
            String(format: String(localized: "settings.ai.local.deletedKept"), locale: .current, folder.path)
        )
        XCTAssertFalse(model.localAIModels.isInstalled(.florence2Base))
    }

    func testModelNeedsEveryRequiredFile() throws {
        let model = LocalModelSpec(folderName: "multi", requiredFiles: ["a.bin", "sub/b.json"], minimumFileBytes: 0)
        try write(defaultRoot.appendingPathComponent("multi/a.bin"), count: 5)
        XCTAssertNil(store().installedBytes(of: model))
        try write(defaultRoot.appendingPathComponent("multi/sub/b.json"), count: 7)
        XCTAssertEqual(store().installedBytes(of: model), 12)
    }

    func testLegacyCleanupDoesNotFollowASymlinkedModelsFolder() throws {
        let target = disk("SSD").appendingPathComponent("RollTagModels")
        try write(target.appendingPathComponent("joytag/mine.bin"), count: 3)
        try write(home.appendingPathComponent("joytag/model.onnx"), count: 3)
        try fm.createSymbolicLink(at: defaultRoot, withDestinationURL: target)
        store().cleanupLegacyJoyTag()
        XCTAssertFalse(exists(home.appendingPathComponent("joytag")))
        XCTAssertTrue(exists(target.appendingPathComponent("joytag/mine.bin")))
    }

    // MARK: - Preference

    func testPreferenceKeepsEverythingAndOldConfigsDecode() throws {
        let prefs = PreferenceStore(homeDirectory: userHome)
        let old = """
        {"version":1,"warehouses":[{"id":"\(UUID().uuidString)","name":"A","path":"/x"}],
         "ai":{"localAIEnabled":false,"localAIScheme":"ram_plus","geminiApiKey":"k","geminiModel":"gemini-3.5-flash",
               "openaiModel":"gpt-4o","skipImplausibleCaptureDates":false},
         "recentCustomTags":["雪"],"invertTwoFingerPan":true,"primaryDisplayID":7,"fontSizeStep":1,
         "showsAudioWaveform":false,"mcp":{"enabled":true,"allowedWarehouseIDs":[],"shareGPS":true}}
        """
        try Data(old.utf8).write(to: prefs.configURL)
        let before = try prefs.load()
        XCTAssertNil(before.ai.modelsFolder)
        XCTAssertEqual(before.ai.localAIScheme, .qwen4B, "RAM++ never ran and is gone")
        try prefs.save(before)
        XCTAssertFalse(try String(contentsOf: prefs.configURL, encoding: .utf8).contains("modelsFolder"))

        var changed = before
        changed.ai.modelsFolder = "/Volumes/X/RollTagModels"
        try prefs.save(changed)
        var after = try prefs.load()
        XCTAssertEqual(after, changed)
        after.ai.modelsFolder = nil
        XCTAssertEqual(after, before)

        // A value of the wrong type falls back to the default and costs nothing else.
        try Data(old.replacingOccurrences(of: "\"localAIEnabled\"", with: "\"modelsFolder\":5,\"localAIEnabled\"").utf8)
            .write(to: prefs.configURL)
        XCTAssertEqual(try prefs.load(), before)
    }

    // MARK: - Choosing a folder

    func testWholeDiskUsesItsOwnSubfolder() throws {
        let path = try store().checkedFolder(for: disk("SSD"), warehouses: [])
        XCTAssertEqual(path, disk("SSD").appendingPathComponent("RollTagModels").path)
        XCTAssertEqual(tree(disk("SSD")), [], "nothing is made until the change is confirmed")
    }

    func testWarehousesAndTheirDataAreRefused() throws {
        let root = disk("SSD").appendingPathComponent("北海道")
        let inside = root.appendingPathComponent("models")
        try fm.createDirectory(at: inside, withIntermediateDirectories: true)
        let warehouses = [warehouse(root)]
        assertThrows(.insideWarehouse("北海道")) { _ = try store().checkedFolder(for: root, warehouses: warehouses) }
        assertThrows(.insideWarehouse("北海道")) { _ = try store().checkedFolder(for: inside, warehouses: warehouses) }
        // The same through a symlink.
        let link = temp.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: inside)
        assertThrows(.insideWarehouse("北海道")) { _ = try store().checkedFolder(for: link, warehouses: warehouses) }

        let parent = temp.appendingPathComponent("footage")
        try fm.createDirectory(at: parent.appendingPathComponent("trip"), withIntermediateDirectories: true)
        assertThrows(.containsWarehouse("北海道")) {
            _ = try store().checkedFolder(for: parent, warehouses: [warehouse(parent.appendingPathComponent("trip"))])
        }
        // A sibling that only starts with the same name is fine, and so is a disk that holds a warehouse.
        let sibling = disk("SSD").appendingPathComponent("北海道 2")
        try fm.createDirectory(at: sibling, withIntermediateDirectories: true)
        XCTAssertEqual(try store().checkedFolder(for: sibling, warehouses: warehouses), sibling.path)
        XCTAssertNoThrow(try store().checkedFolder(for: disk("SSD"), warehouses: warehouses))
        // A whole disk that is itself a warehouse is not.
        assertThrows(.insideWarehouse("北海道")) {
            _ = try store().checkedFolder(for: disk("SSD"), warehouses: [warehouse(disk("SSD"))])
        }

        let data = temp.appendingPathComponent("old/.rolltag/thumbs")
        try fm.createDirectory(at: data, withIntermediateDirectories: true)
        assertThrows(.insideRollTagData) { _ = try store().checkedFolder(for: data, warehouses: []) }
    }

    func testOtherSpellingsOfAPathDoNotGetAroundTheWarehouseCheck() throws {
        // The same folder as seen from the data volume: no symlink, another path.
        let root = temp.appendingPathComponent("warehouse")
        let inside = root.appendingPathComponent("models")
        try fm.createDirectory(at: inside, withIntermediateDirectories: true)
        let spelled = "/System/Volumes/Data" + inside.path
        try XCTSkipUnless(fm.fileExists(atPath: spelled), "no firmlinks here")
        assertThrows(.insideWarehouse("北海道")) {
            _ = try store().checkedFolder(for: URL(fileURLWithPath: spelled), warehouses: [warehouse(root)])
        }
        assertThrows(.containsWarehouse("北海道")) {
            _ = try store().checkedFolder(
                for: URL(fileURLWithPath: "/System/Volumes/Data" + root.path), warehouses: [warehouse(inside)]
            )
        }
        // Also when neither folder exists, and not for a neighbour.
        let gone = temp.path + "/gone"
        XCTAssertTrue(LocalModelPath.isInside("/System/Volumes/Data" + gone + "/a/b", gone + "/a"))
        XCTAssertFalse(LocalModelPath.isInside("/System/Volumes/Data" + gone + "/ab", gone + "/a"))
        XCTAssertFalse(LocalModelPath.isInside("/System/Volumes/Data" + temp.path, inside.path))
        XCTAssertTrue(LocalModelPath.isSame(spelled, inside.path))
        XCTAssertEqual(LocalModelPath.resolved("/System/Volumes/Data/Volumes/RollTag-X/a"), "/Volumes/RollTag-X/a")
    }

    func testDefaultFolderGetsTheSameChecks() throws {
        let other = store(temp.appendingPathComponent("other").path)
        let root = disk("SSD").appendingPathComponent("北海道")
        let warehouses = [warehouse(root)]
        func link(to target: URL) throws {
            try? fm.removeItem(at: defaultRoot)
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: defaultRoot, withDestinationURL: target)
        }
        try link(to: root.appendingPathComponent("models"))
        assertThrows(.insideWarehouse("北海道")) { _ = try other.checkedDefaultFolder(warehouses: warehouses) }
        // Already in use: going back to the default spelling changes nothing on disk.
        let same = store(root.appendingPathComponent("models").path)
        XCTAssertEqual(try same.checkedDefaultFolder(warehouses: warehouses), root.appendingPathComponent("models").path)

        try link(to: temp.appendingPathComponent("old/.rolltag/x"))
        assertThrows(.insideRollTagData) { _ = try other.checkedDefaultFolder(warehouses: warehouses) }
        let inModel = temp.appendingPathComponent("other/florence2/x")
        try link(to: inModel)
        assertThrows(.insideModel("florence2")) { _ = try other.checkedDefaultFolder(warehouses: warehouses) }

        // A link to a whole disk stays that disk, not a RollTagModels folder on it.
        try link(to: disk("SSD"))
        assertThrows(.containsWarehouse("北海道")) { _ = try other.checkedDefaultFolder(warehouses: warehouses) }
        XCTAssertEqual(try other.checkedDefaultFolder(warehouses: []), disk("SSD").path)
    }

    func testUnusableFoldersAreRefused() throws {
        let readOnly = temp.appendingPathComponent("read-only")
        try fm.createDirectory(at: readOnly, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o555])
        assertThrows(.notWritable(readOnly.path)) { _ = try store().checkedFolder(for: readOnly, warehouses: []) }
        let file = temp.appendingPathComponent("file")
        try write(file, count: 1)
        assertThrows(.notAFolder(file.path)) { _ = try store().checkedFolder(for: file, warehouses: []) }
        try write(disk("SSD").appendingPathComponent("RollTagModels"), count: 1)
        assertThrows(.notAFolder(disk("SSD").appendingPathComponent("RollTagModels").path)) {
            _ = try store().checkedFolder(for: disk("SSD"), warehouses: [])
        }
        let gone = temp.appendingPathComponent("Volumes/T7/models")
        assertThrows(.diskMissing("T7")) { _ = try store().checkedFolder(for: gone, warehouses: []) }
        // A model's own folder, or a parent that would make the current folder look like a model.
        let model = defaultRoot.appendingPathComponent("florence2")
        try fm.createDirectory(at: model, withIntermediateDirectories: true)
        assertThrows(.insideModel("florence2")) { _ = try store().checkedFolder(for: model, warehouses: []) }
        assertThrows(.insideModel("florence2")) {
            _ = try store(model.path).checkedFolder(for: defaultRoot, warehouses: [])
        }
        XCTAssertEqual(tree(readOnly) + tree(model), [], "write checks leave nothing behind")
    }

    // MARK: - Moving

    private var newRoot: URL { disk("SSD").appendingPathComponent("RollTagModels") }

    private func mover(
        models: [LocalModelSpec] = LocalAIStore.knownModels, freeSpace: @escaping @Sendable (String) -> Int64? = { _ in .max }
    ) -> LocalModelsMover {
        LocalModelsMover(from: defaultRoot.path, to: newRoot.path, models: models, store: store(), freeSpace: freeSpace)
    }

    /// Two known models (one with a file of the user's inside), a model RollTag does not know, and a loose file.
    private func fillDefaultRoot() throws {
        try write(defaultRoot.appendingPathComponent("florence2/model.onnx"), 1)
        try write(defaultRoot.appendingPathComponent("florence2/.DS_Store"), count: 4)
        try write(defaultRoot.appendingPathComponent("ram_plus/model.onnx"), 2, count: 5_000_000)
        try write(defaultRoot.appendingPathComponent("ram_plus/extra/vocab.txt"), 3, count: 10)
        try write(defaultRoot.appendingPathComponent("siglip2-base-coreml/weights.bin"), 4, count: 10)
        try write(defaultRoot.appendingPathComponent("notes.txt"), 5, count: 10)
    }

    func testMoveCopiesVerifiesThenRemovesOnlyKnownModels() throws {
        try fillDefaultRoot()
        let progress = Progress()
        let receipt = try mover().copy { progress.append($0) }
        XCTAssertTrue(exists(defaultRoot.appendingPathComponent("ram_plus/model.onnx")), "sources stay until the setting is saved")
        XCTAssertEqual(tree(newRoot), [
            "florence2", "florence2/model.onnx", "ram_plus", "ram_plus/model.onnx",
        ])
        XCTAssertEqual(try Data(contentsOf: newRoot.appendingPathComponent("ram_plus/model.onnx")), Data(repeating: 2, count: 5_000_000))
        XCTAssertEqual(progress.values, progress.values.sorted())
        XCTAssertEqual(progress.values.last, 1)

        XCTAssertEqual(mover().removeSources(receipt), .init(folders: [ramPlus]))
        XCTAssertEqual(tree(defaultRoot), afterMove)
    }

    private var ramPlus: String { defaultRoot.appendingPathComponent("ram_plus").path }
    /// What `fillDefaultRoot` made and a move leaves alone.
    private let afterMove = [
        "notes.txt", "ram_plus", "ram_plus/extra", "ram_plus/extra/vocab.txt",
        "siglip2-base-coreml", "siglip2-base-coreml/weights.bin",
    ]

    func testMoveCarriesEveryFileOfAModelInSeveralFolders() throws {
        let folder = defaultRoot.appendingPathComponent("multi")
        try write(folder.appendingPathComponent("a.bin"), 1, count: 5)
        try write(folder.appendingPathComponent("sub/deep/b.json"), 2, count: 5)
        try write(folder.appendingPathComponent("sub/.DS_Store"), count: 1)
        let receipt = try mover(models: [multi]).copy { _ in }
        XCTAssertEqual(mover(models: [multi]).removeSources(receipt), .init())
        XCTAssertFalse(exists(folder))
        XCTAssertEqual(
            tree(newRoot.appendingPathComponent("multi")), ["a.bin", "sub", "sub/deep", "sub/deep/b.json"]
        )
    }

    func testOriginalStaysWhenItsCopyIsGoneOrChanged() throws {
        try fillDefaultRoot()
        // One copied, one that was already there.
        try write(newRoot.appendingPathComponent("ram_plus/model.onnx"), 2, count: 5_000_000)
        let receipt = try mover().copy { _ in }
        try fm.removeItem(at: newRoot.appendingPathComponent("florence2/model.onnx"))
        try write(newRoot.appendingPathComponent("ram_plus/model.onnx"), 9, count: 5_000_000)
        let before = tree(defaultRoot)
        XCTAssertEqual(mover().removeSources(receipt).files.sorted(), ["florence2", "ram_plus"].map {
            defaultRoot.appendingPathComponent("\($0)/model.onnx").path
        })
        XCTAssertEqual(tree(defaultRoot), before.filter { $0 != "florence2/.DS_Store" })
    }

    func testProbeTellsOneFolderFromTwo() throws {
        let a = temp.appendingPathComponent("a")
        let b = temp.appendingPathComponent("b")
        let alias = temp.appendingPathComponent("alias")
        try fm.createDirectory(at: a, withIntermediateDirectories: true)
        try fm.createDirectory(at: b, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: a)
        XCTAssertTrue(try LocalModelPath.isSameByProbe(a.path, alias.path))
        XCTAssertFalse(try LocalModelPath.isSameByProbe(a.path, b.path))
        XCTAssertEqual(tree(a) + tree(b), [])
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: b.path)
        assertThrows(.notWritable(b.path)) { _ = try LocalModelPath.isSameByProbe(a.path, b.path) }
    }

    @MainActor
    func testAShareMountedTwiceIsOneFolder() async throws {
        try fillDefaultRoot()
        try write(newRoot.appendingPathComponent("florence2/model.onnx"), 1)
        try write(newRoot.appendingPathComponent("ram_plus/model.onnx"), 2, count: 5_000_000)
        let before = (tree(defaultRoot), tree(newRoot))
        shareMountedTwice = true
        let receipt = try mover().copy { _ in }
        XCTAssertTrue(receipt.sources.isEmpty)
        XCTAssertEqual(mover().removeSources(receipt), .init())

        let model = appModel()
        model.requestModelsFolder(newRoot)
        XCTAssertNil(model.pendingModelsChange, "nothing to ask, nothing to move")
        XCTAssertEqual(try savedFolder(), newRoot.path)
        XCTAssertEqual(tree(defaultRoot), before.0)
        XCTAssertEqual(tree(newRoot), before.1)
    }

    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Double] = []
        var values: [Double] { lock.withLock { stored } }
        func append(_ value: Double) { lock.withLock { stored.append(value) } }
    }

    func testMoveNeverOverwritesADifferentFile() throws {
        try fillDefaultRoot()
        for other in [1_200_000, 7] {   // same size with other content, and another size
            try write(newRoot.appendingPathComponent("florence2/model.onnx"), 9, count: other)
            let before = (tree(defaultRoot), tree(newRoot))
            assertThrows(.conflict(newRoot.appendingPathComponent("florence2/model.onnx").path)) {
                _ = try mover().copy { _ in }
            }
            XCTAssertEqual(tree(defaultRoot), before.0)
            XCTAssertEqual(tree(newRoot), before.1)
            XCTAssertEqual(try Data(contentsOf: newRoot.appendingPathComponent("florence2/model.onnx")).first, 9)
        }
    }

    func testMoveAcceptsAnIdenticalFileAlreadyThere() throws {
        try fillDefaultRoot()
        let existing = newRoot.appendingPathComponent("florence2/model.onnx")
        try write(existing, 1)
        try write(newRoot.appendingPathComponent("mine.txt"), count: 2)
        let receipt = try mover().copy { _ in }
        // Undo keeps what was there before the move.
        mover().undo(receipt)
        XCTAssertEqual(tree(newRoot), ["florence2", "florence2/model.onnx", "mine.txt"])
        XCTAssertEqual(mover().removeSources(try mover().copy { _ in }), .init(folders: [ramPlus]))
        XCTAssertFalse(exists(defaultRoot.appendingPathComponent("florence2")))
        XCTAssertTrue(exists(existing))
    }

    func testMoveNeverDeletesWhenBothPlacesAreTheSameFolder() throws {
        // The new folder's florence2 is a link back to the old one; ram_plus is an ordinary move.
        try fillDefaultRoot()
        try fm.createDirectory(at: newRoot, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            at: newRoot.appendingPathComponent("florence2"),
            withDestinationURL: defaultRoot.appendingPathComponent("florence2")
        )
        _ = mover().removeSources(try mover().copy { _ in })
        XCTAssertTrue(exists(defaultRoot.appendingPathComponent("florence2/model.onnx")))
        XCTAssertFalse(exists(defaultRoot.appendingPathComponent("ram_plus/model.onnx")))

        // Two hard links of one file: also the same file.
        try write(defaultRoot.appendingPathComponent("ram_plus/model.onnx"), 2)
        try fm.removeItem(at: newRoot.appendingPathComponent("ram_plus/model.onnx"))
        try fm.linkItem(
            at: defaultRoot.appendingPathComponent("ram_plus/model.onnx"),
            to: newRoot.appendingPathComponent("ram_plus/model.onnx")
        )
        let ramOnly = mover(models: [LocalAIStore.knownModels[1]])
        _ = ramOnly.removeSources(try ramOnly.copy { _ in })
        XCTAssertTrue(exists(defaultRoot.appendingPathComponent("ram_plus/model.onnx")))
    }

    func testCancelledMoveCleansUpOnlyItsOwnFiles() async throws {
        try fillDefaultRoot()
        try write(newRoot.appendingPathComponent("mine.txt"), count: 2)
        let before = (tree(defaultRoot), tree(newRoot))
        let mover = mover()
        let task = Task.detached {
            // Past the first model (copied and in place), in the middle of the second.
            _ = try mover.copy { fraction in
                if fraction > 0.5 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            try await task.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(tree(defaultRoot), before.0)
        XCTAssertEqual(tree(newRoot), before.1)
    }

    func testMoveChecksFreeSpaceBeforeWriting() throws {
        try fillDefaultRoot()
        let needed = Int64(1_200_000 + 5_000_000) + LocalModelsMover.spaceMargin
        assertThrows(.notEnoughSpace(needed: needed, free: needed - 1)) {
            _ = try mover(freeSpace: { _ in needed - 1 }).copy { _ in }
        }
        XCTAssertFalse(exists(newRoot))
        XCTAssertNoThrow(try mover(freeSpace: { _ in needed }).copy { _ in })
        // Files already there need no space.
        XCTAssertNoThrow(try mover(freeSpace: { _ in 0 }).copy { _ in })
    }

    func testMoveRefusesAModelMadeOfLinks() throws {
        try fillDefaultRoot()
        // A link of the user's is none of RollTag's business; one in place of the model file is refused.
        let own = defaultRoot.appendingPathComponent("ram_plus/blob")
        try fm.createSymbolicLink(at: own, withDestinationURL: defaultRoot.appendingPathComponent("notes.txt"))
        let file = defaultRoot.appendingPathComponent("florence2/model.onnx")
        try fm.removeItem(at: file)
        try fm.createSymbolicLink(at: file, withDestinationURL: defaultRoot.appendingPathComponent("notes.txt"))
        assertThrows(.unsupportedItem(file.path)) { _ = try mover().copy { _ in } }
        XCTAssertFalse(exists(newRoot))
        try fm.removeItem(at: file)
        _ = mover().removeSources(try mover().copy { _ in })
        XCTAssertTrue(exists(own))
        XCTAssertFalse(exists(newRoot.appendingPathComponent("ram_plus/blob")))
    }

    func testMoveToAnUnpluggedDiskSaysSo() throws {
        try fillDefaultRoot()
        let before = tree(defaultRoot)
        let mover = mover()
        try unplug()
        assertThrows(.diskMissing("SSD")) { _ = try mover.copy { _ in } }
        XCTAssertEqual(tree(defaultRoot), before)
        XCTAssertFalse(exists(disk("SSD")))
    }

    func testFilesChangedAfterTheCopyAreKept() throws {
        try fillDefaultRoot()
        let receipt = try mover().copy { _ in }
        try write(defaultRoot.appendingPathComponent("florence2/model.onnx"), 7)
        try write(defaultRoot.appendingPathComponent("ram_plus/new.txt"), count: 3)
        XCTAssertEqual(mover().removeSources(receipt), .init(
            files: [defaultRoot.appendingPathComponent("florence2/model.onnx").path], folders: [ramPlus]
        ))
        XCTAssertTrue(exists(defaultRoot.appendingPathComponent("florence2/model.onnx")))
        XCTAssertTrue(exists(defaultRoot.appendingPathComponent("ram_plus/new.txt")))
        XCTAssertFalse(exists(defaultRoot.appendingPathComponent("ram_plus/model.onnx")))
    }

    // MARK: - Unfinished downloads

    private var smallPartial: String { Self.small.download!.files[1].partialPath }

    func testMoveTakesUnfinishedDownloadsAlong() async throws {
        let (from, to) = (defaultRoot.appendingPathComponent("small"), newRoot.appendingPathComponent("small"))
        try write(from.appendingPathComponent("config.json"), count: 2)
        try write(from.appendingPathComponent(smallPartial), 6, count: 400)
        try write(from.appendingPathComponent(LocalAIStore.partialPrefix + "old"), count: 1)      // of no use to anyone
        let mover = LocalModelsMover(from: defaultRoot.path, to: newRoot.path, models: [Self.small], store: store())
        XCTAssertEqual(mover.removeSources(try mover.copy { _ in }), .init())
        XCTAssertFalse(exists(from))
        XCTAssertEqual(try Data(contentsOf: to.appendingPathComponent(smallPartial)), Data(repeating: 6, count: 400))
        XCTAssertEqual(store(newRoot.path).unfinishedBytes(of: Self.small), 402)
    }

    /// The new place has some of its own: neither is lost, and the notice says so.
    func testUnfinishedDownloadsInBothPlacesAreKept() throws {
        let (from, to) = (defaultRoot.appendingPathComponent("small"), newRoot.appendingPathComponent("small"))
        try write(from.appendingPathComponent("config.json"), count: 2)
        try write(from.appendingPathComponent(smallPartial), 6, count: 400)
        try write(to.appendingPathComponent(smallPartial), 6, count: 300)
        let mover = LocalModelsMover(from: defaultRoot.path, to: newRoot.path, models: [Self.small], store: store())
        let left = mover.removeSources(try mover.copy { _ in })
        XCTAssertEqual(left, .init(partials: [from.appendingPathComponent(smallPartial).path]))
        XCTAssertEqual(try Data(contentsOf: from.appendingPathComponent(smallPartial)).count, 400)
        XCTAssertEqual(try Data(contentsOf: to.appendingPathComponent(smallPartial)).count, 300)
        XCTAssertTrue(exists(to.appendingPathComponent("config.json")))
    }

    /// Nothing but the start of one file is still something to ask about.
    func testAnUnfinishedDownloadCountsAsSomethingToMove() throws {
        let spec = try XCTUnwrap(LocalAIStore.spec(for: .qwen4B))
        let partial = try XCTUnwrap(spec.download?.files.last).partialPath
        try write(defaultRoot.appendingPathComponent(spec.folderName).appendingPathComponent(partial), count: 50)
        let movable = store().movableModels()
        XCTAssertEqual(movable.models, [spec])
        XCTAssertEqual(movable.bytes, 50)
        XCTAssertNil(try store().delete(spec), "deleting the model still takes it")
        XCTAssertFalse(exists(defaultRoot.appendingPathComponent(spec.folderName)))
    }

    // MARK: - Downloads

    /// Two small files standing in for a model, one of them in a subfolder.
    private static let parts = ["config.json": Data("{}".utf8), "sub/weights.bin": Data(repeating: 6, count: 1000)]
    private static let small = LocalModelSpec(folderName: "small", download: LocalModelDownload(
        repository: "a/b", revision: "r", files: parts.sorted { $0.key < $1.key }.map {
            .init(path: $0.key, bytes: Int64($0.value.count), sha256: SHA256.hash(data: $0.value).map { String(format: "%02x", $0) }.joined())
        }
    ))

    private func request(_ installer: LocalAIInstaller, _ store: LocalAIStore) async throws {
        try await installer.ensureInstalled(scheme: .qwen4B, store: store) { _ in }
    }

    private func installer(
        _ change: @escaping @Sendable (Data) -> Data = { $0 }, before: @escaping @Sendable () throws -> Void = {}
    ) -> LocalAIInstaller {
        LocalAIInstaller(fetch: { _, file, partial, progress in
            try before()
            try change(Self.parts[file.path]!).write(to: URL(fileURLWithPath: partial))
            progress(file.bytes)
        }, spec: { _ in Self.small })
    }

    func testDownloadGoesToTheConfiguredFolder() async throws {
        // Left by a download that crashed: never a model, and cleared by the next one.
        let folder = newRoot.appendingPathComponent("small")
        try write(folder.appendingPathComponent(LocalAIStore.partialPrefix + "old"))
        XCTAssertNil(store(newRoot.path).installedBytes(of: Self.small))
        try await request(installer(), store(newRoot.path))
        XCTAssertEqual(store(newRoot.path).installedBytes(of: Self.small), 1002)
        XCTAssertEqual(tree(folder), ["config.json", "sub", "sub/weights.bin"])
        XCTAssertFalse(exists(defaultRoot))
    }

    func testDownloadWhoseDiskGoesAwayLeavesNothing() async throws {
        let configured = store(newRoot.path)
        do {
            try await request(installer(before: { [self] in try unplug() }), configured)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? LocalModelsError, .diskMissing("SSD"))
        }
        XCTAssertFalse(exists(disk("SSD")))
        // And it does not even start while the disk is away.
        do {
            try await request(installer(before: { XCTFail("downloaded") }), configured)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? LocalModelsError, .diskMissing("SSD"))
        }
    }

    func testCancelledDownloadIsNotInstalled() async throws {
        let started = expectation(description: "started")
        let installer = LocalAIInstaller(fetch: { _, _, _, _ in
            started.fulfill()
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }, spec: { _ in Self.small })
        let configured = store(newRoot.path)
        let task = Task { try await request(installer, configured) }
        await fulfillment(of: [started], timeout: 5)
        await installer.cancel(scheme: .qwen4B)
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertNil(configured.installedBytes(of: Self.small))
        let running = await installer.isDownloading(scheme: .qwen4B)
        XCTAssertFalse(running)
    }

    func testWrongDownloadIsNotInstalled() async throws {
        // Same size, one byte off; and a file that is too long.
        for change in [{ Data($0.dropLast() + [0xFF]) }, { $0 + Data([1]) }] as [@Sendable (Data) -> Data] {
            do {
                try await request(installer(change), store(newRoot.path))
                XCTFail("expected an error")
            } catch {
                XCTAssertEqual(error as? LocalModelsError, .downloadCorrupt("config.json"))
            }
            XCTAssertNil(store(newRoot.path).installedBytes(of: Self.small))
            XCTAssertEqual(tree(newRoot.appendingPathComponent("small")), ["sub"], "nothing wrong is kept to go on from")
        }
    }

    func testRetiredModelsAreNotDownloaded() async throws {
        do {
            try await LocalAIInstaller(fetch: { _, _, _, _ in XCTFail("downloaded") })
                .ensureInstalled(scheme: .ramPlus, store: store()) { _ in }
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? LocalModelsError, .notDownloadable)
        }
    }

    /// The whole repository, as downloaded by hand, moves and goes away together.
    func testDeletingQwenAlsoRemovesWhatCameWithIt() throws {
        let folder = defaultRoot.appendingPathComponent("qwen3-vl-4b-4bit")
        for name in ["config.json", "vocab.json", "README.md", "SOURCE.json"] {
            try write(folder.appendingPathComponent(name), count: 3)
        }
        XCTAssertFalse(store().isInstalled(scheme: .qwen4B))
        XCTAssertNil(try store().delete(XCTUnwrap(LocalAIStore.spec(for: .qwen4B))))
        XCTAssertFalse(exists(folder))
    }

    /// Files of the right size that take no space.
    private func installQwen(_ scheme: LocalAIScheme = .qwen4B, in root: URL) throws {
        let spec = try XCTUnwrap(LocalAIStore.spec(for: scheme))
        let folder = root.appendingPathComponent(spec.folderName)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in try XCTUnwrap(spec.download).files {
            let path = folder.appendingPathComponent(file.path).path
            XCTAssertTrue(fm.createFile(atPath: path, contents: nil))
            XCTAssertEqual(truncate(path, off_t(file.bytes)), 0)
        }
    }

    // MARK: - App model

    @MainActor
    private func appModel(
        installer: LocalAIInstaller? = nil, freeSpace: @escaping @Sendable (String) -> Int64? = { _ in .max },
        clipAnswer: @escaping ClipDescriber.Answer = { _, _, _ in throw CancellationError() }
    ) -> AppModel {
        let model = AppModel(
            store: PreferenceStore(homeDirectory: userHome),
            catalog: TagCatalog(categories: []),
            modelVolumes: volumes,
            modelInstaller: installer ?? LocalAIInstaller(fetch: { _, _, _, _ in throw CancellationError() }),
            modelFreeSpace: freeSpace,
            clipAnswer: clipAnswer
        )
        model.refreshLocalAIModels()
        return model
    }

    private func savedFolder() throws -> String? { try PreferenceStore(homeDirectory: userHome).load().ai.modelsFolder }

    @MainActor
    func testChangingWithNothingToMoveJustChanges() throws {
        let model = appModel()
        model.requestModelsFolder(disk("SSD"))
        XCTAssertNil(model.pendingModelsChange)
        XCTAssertEqual(try savedFolder(), newRoot.path)
        XCTAssertEqual(model.localAIModels.location, .ready(newRoot))
        model.requestModelsFolder(nil)
        XCTAssertNil(try savedFolder())
        XCTAssertEqual(model.localAIModels.location, .notCreated(defaultRoot))
    }

    @MainActor
    func testMoveAsksThenMovesAndSaves() async throws {
        try fillDefaultRoot()
        let model = appModel()
        model.requestModelsFolder(disk("SSD"))
        let change = try XCTUnwrap(model.pendingModelsChange)
        XCTAssertEqual(change.models, Array(LocalAIStore.knownModels.prefix(2)), "the ones that are there")
        XCTAssertEqual(change.bytes, 6_200_000)
        XCTAssertNil(try savedFolder())
        XCTAssertFalse(exists(newRoot))

        model.moveModels(change)
        XCTAssertEqual(model.modelsFolderBlock, .moving)
        model.requestModelsFolder(nil)
        XCTAssertEqual(model.modelsFolderNotice?.isError, true, "no second change while moving")
        model.deleteLocalAIModel(.florence2Base)
        model.downloadLocalAIModel(.qwen4B)
        XCTAssertTrue(model.localAIDownloadProgress.isEmpty)
        await model.waitForModelsMove()

        XCTAssertNil(model.modelsFolderBlock)
        let kept = String(format: String(localized: "models.move.keptOwn"), locale: .current, ramPlus)
        XCTAssertEqual(
            model.modelsFolderNotice,
            LocalModelsNotice(text: String(localized: "models.move.done") + "\n" + kept, isError: false)
        )
        XCTAssertEqual(try savedFolder(), newRoot.path)
        XCTAssertTrue(model.localAIModels.isInstalled(.ramPlus))
        XCTAssertEqual(tree(defaultRoot), afterMove)
    }

    @MainActor
    func testOnlyChangeLeavesFilesAndCancelLeavesEverything() throws {
        try fillDefaultRoot()
        let before = tree(defaultRoot)
        let model = appModel()
        model.requestModelsFolder(disk("SSD"))
        model.pendingModelsChange = nil     // 取消
        XCTAssertNil(try savedFolder())
        XCTAssertFalse(exists(newRoot))
        model.requestModelsFolder(disk("SSD"))
        model.changeModelsFolder(try XCTUnwrap(model.pendingModelsChange))
        XCTAssertEqual(try savedFolder(), newRoot.path)
        XCTAssertEqual(tree(defaultRoot), before)
        XCTAssertFalse(model.localAIModels.isInstalled(.florence2Base))
    }

    @MainActor
    func testFailedAndCancelledMovesChangeNothing() async throws {
        try fillDefaultRoot()
        let before = tree(defaultRoot)

        let full = appModel(freeSpace: { _ in 1 })
        full.requestModelsFolder(disk("SSD"))
        full.moveModels(try XCTUnwrap(full.pendingModelsChange))
        await full.waitForModelsMove()
        XCTAssertEqual(full.modelsFolderNotice?.isError, true)

        let cancelled = appModel()
        cancelled.requestModelsFolder(disk("SSD"))
        cancelled.moveModels(try XCTUnwrap(cancelled.pendingModelsChange))
        cancelled.cancelModelsMove()
        await cancelled.waitForModelsMove()
        XCTAssertEqual(cancelled.modelsFolderNotice?.text, String(localized: "models.move.cancelled"))

        // The copy works but config.json cannot be written.
        let unsaved = appModel()
        unsaved.requestModelsFolder(disk("SSD"))
        let config = home.appendingPathComponent("config.json")
        try? fm.removeItem(at: config)
        try fm.createDirectory(at: config.appendingPathComponent("x"), withIntermediateDirectories: true)
        unsaved.moveModels(try XCTUnwrap(unsaved.pendingModelsChange))
        await unsaved.waitForModelsMove()
        XCTAssertEqual(unsaved.modelsFolderNotice?.isError, true)

        for model in [full, cancelled, unsaved] {
            XCTAssertNil(model.preference.ai.modelsFolder)
            XCTAssertNil(model.activeModelsMove)
            XCTAssertTrue(model.localAIModels.isInstalled(.florence2Base))
        }
        XCTAssertEqual(tree(defaultRoot), before)
        XCTAssertFalse(exists(newRoot))
    }

    @MainActor
    func testSameRealFolderIsOnlyASettingChange() throws {
        // This Mac: ~/rolltag/models is a link to the folder on the SSD, and the user picks that folder.
        try write(newRoot.appendingPathComponent("florence2/model.onnx"))
        try fm.createSymbolicLink(at: defaultRoot, withDestinationURL: newRoot)
        let model = appModel()
        for picked in [newRoot, disk("SSD")] {
            model.requestModelsFolder(picked)
            XCTAssertNil(model.pendingModelsChange)
            XCTAssertNil(try savedFolder(), "what the default links to is the default")
            XCTAssertTrue(model.localAIModels.isInstalled(.florence2Base))
        }
        // An older setting that spells the folder out.
        model.preference.ai.modelsFolder = newRoot.path
        // Back to the default works even with the SSD unplugged, since it is the same place.
        try unplug()
        model.requestModelsFolder(nil)
        XCTAssertNil(try savedFolder())
        XCTAssertEqual(model.localAIModels.location.missingDisk, "SSD")
        try plugIn()
        XCTAssertTrue(exists(newRoot.appendingPathComponent("florence2/model.onnx")))
    }

    @MainActor
    func testTaggingWithAnUnpluggedDiskPromptsWithoutDownload() async throws {
        try installQwen(in: newRoot)
        var file = PreferenceFile.empty
        file.ai.modelsFolder = newRoot.path
        file.ai.localAIScheme = .qwen4B
        let model = appModel()
        model.preference = file
        model.refreshLocalAIModels()
        XCTAssertTrue(model.localAIModels.isInstalled(.qwen4B))

        try unplug()
        await model.tagWithAI(ids: [UUID()])
        XCTAssertEqual(model.missingLocalModelPrompt?.scheme, .qwen4B)
        XCTAssertEqual(model.localAIModels.location.missingDisk, "SSD")
        XCTAssertFalse(model.isBusy)
        model.downloadAndTagWithMissingModel()
        XCTAssertTrue(model.localAIDownloadProgress.isEmpty, "a download is not the fix")
        XCTAssertTrue(model.statusMessage.contains("SSD"))
        XCTAssertFalse(exists(disk("SSD")))

        // What the mount notification does.
        try plugIn()
        model.refreshLocalAIModels()
        XCTAssertNil(model.localAIModels.location.missingDisk)
        XCTAssertTrue(model.localAIModels.isInstalled(.qwen4B))
    }

    @MainActor
    func testUnpluggingDuringABatchStopsItInsteadOfUsingTheCloud() async throws {
        try installQwen(in: newRoot)
        let root = temp.appendingPathComponent("warehouse")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let item = warehouse(root)
        let db = try WarehouseDatabase(rootURL: root, warehouseID: item.id)
        let image = NSImage(size: NSSize(width: 64, height: 64))
        image.lockFocus()
        NSColor.red.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 64, height: 64)).fill()
        image.unlockFocus()
        let png = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation))?.representation(using: .png, properties: [:]))
        var ids: [UUID] = []
        for name in ["1.png", "2.png"] {
            try png.write(to: root.appendingPathComponent(name))
            let id = UUID()
            ids.append(id)
            try db.insert(FootageSnapshot(
                id: id, relativePath: name, filename: name, size: Int64(png.count), mtime: 1, contentHash: name, phash: nil,
                status: .available, tags: [], userNotes: "", parentID: nil, duration: nil, width: 64, height: 64,
                capturedAt: nil, needsReanalysis: false, capturedAtHasTimeZone: true, latitude: nil, longitude: nil, gpsSource: nil
            ))
        }
        // The model is read from the disk when the first clip is described.
        let model = appModel(clipAnswer: { [self] _, _, _ in
            try unplug()
            throw CocoaError(.fileReadNoSuchFile)
        })
        model.preference.warehouses = [item]
        model.preference.ai.modelsFolder = newRoot.path
        model.preference.ai.localAIScheme = .qwen4B
        // The cloud is first asked when a local model fails; an unplugged disk must not get that far.
        model.preference.ai.geminiApiKey = "not-a-real-key"
        model.refreshOnlineState()
        model.reloadFootage()
        XCTAssertEqual(model.warehouses.first?.footage.count, 2)

        await model.tagWithAI(ids: ids, requireConfirmation: false)
        XCTAssertNil(model.missingLocalModelPrompt)
        await model.runClipTagging(try XCTUnwrap(model.clipPlan), retag: false)
        let summary = try XCTUnwrap(model.clipSummary)
        XCTAssertEqual(summary.problem, LocalModelsError.diskMissing("SSD").localizedDescription)
        XCTAssertEqual([summary.done, summary.failures.count, summary.left], [0, 1, 1])
        XCTAssertTrue(model.warehouses.first?.footage.allSatisfy { $0.tags.isEmpty } == true)
        XCTAssertEqual(model.localAIModels.location.missingDisk, "SSD")
        XCTAssertNil(model.modelsFolderBlock)
        XCTAssertFalse(model.isBusy)
    }

    func testEngineNamesTheUnpluggedDisk() async throws {
        let configured = store(newRoot.path)
        try unplug()
        for scheme in [LocalAIScheme.qwen4B, .qwen2B] {
            assertThrows(.diskMissing("SSD")) { try configured.requireInstalled(scheme, notReady: "x") }
        }
    }

    @MainActor
    func testRunningDownloadBlocksTheChangeAndShowsInTheEjectMessage() async throws {
        let started = expectation(description: "started")
        let installer = LocalAIInstaller(fetch: { _, _, _, _ in
            started.fulfill()
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        })
        let model = appModel(installer: installer)
        let root = temp.appendingPathComponent("warehouse")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let item = warehouse(root)
        model.preference.warehouses = [item]
        model.refreshOnlineState()

        model.downloadLocalAIModel(.qwen4B)
        await fulfillment(of: [started], timeout: 5)
        XCTAssertEqual(model.modelsFolderBlock, .downloading)
        model.requestModelsFolder(disk("SSD"))
        XCTAssertEqual(model.modelsFolderNotice?.text, LocalModelsBlock.downloading.message)
        XCTAssertNil(model.preference.ai.modelsFolder)

        // Temporary folders share one real volume, so the download is on the ejected warehouse's disk.
        await model.releaseWarehouse(item.id)
        let busy = String(format: String(localized: "warehouse.eject.doneModels"), locale: .current, item.name)
        XCTAssertEqual(model.statusMessage, busy)

        model.cancelLocalAIDownload(.qwen4B)
        for _ in 0..<100 where model.modelsFolderBlock != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(model.modelsFolderBlock)
        model.reconnectWarehouse(item.id)
        await model.releaseWarehouse(item.id)
        let idle = String(format: String(localized: "warehouse.eject.done"), locale: .current, item.name)
        XCTAssertEqual(model.statusMessage, idle, "nothing about models when none are in use")
    }

    func testEveryNewStringExistsInBothLanguages() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("RollTag/Resources/Localizable.xcstrings")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let strings = try XCTUnwrap(object["strings"] as? [String: [String: Any]])
        let keys = strings.keys.filter { key in
            ["models.", "clip.", "ai.error.", "ai.noFrames", "warehouse.db."].contains { key.hasPrefix($0) }
        }
        XCTAssertGreaterThan(keys.count, 30)
        for key in keys {
            let localizations = strings[key]?["localizations"] as? [String: Any]
            XCTAssertEqual(localizations.map { Set($0.keys) }, ["en", "zh-Hant"], key)
        }
    }

    /// A file and why it failed, with the colon of the language.
    func testFailureLineFollowsTheLanguage() throws {
        for (language, line) in [("en", "a.jpg: x"), ("zh-Hant", "a.jpg：x")] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
            let format = try XCTUnwrap(Bundle(path: path)).localizedString(forKey: "clip.summary.failure", value: nil, table: nil)
            XCTAssertEqual(String(format: format, "a.jpg", "x"), line)
        }
    }
}
