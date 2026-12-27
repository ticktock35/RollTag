import XCTest
@testable import RollTag

final class PreferenceTests: XCTestCase {
    func testAddEditRemoveDoNotTouchDiskFiles() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rolltag-pref-\(UUID().uuidString)")
        let warehouse = FileManager.default.temporaryDirectory.appendingPathComponent("rolltag-wh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: warehouse, withIntermediateDirectories: true)
        let clip = warehouse.appendingPathComponent("keep.mov")
        try Data("video".utf8).write(to: clip)

        let store = PreferenceStore(homeDirectory: home)
        var file = PreferenceFile.empty
        file = store.addWarehouse(named: "Travel", path: warehouse.path, to: file)
        XCTAssertEqual(file.warehouses.count, 1)
        XCTAssertTrue(store.isOnline(file.warehouses[0]))

        let id = file.warehouses[0].id
        file = store.updateWarehouse(id: id, name: "Travel 2024", path: nil, in: file)
        XCTAssertEqual(file.warehouses[0].name, "Travel 2024")

        try store.save(file)
        let loaded = try store.load()
        XCTAssertEqual(loaded.warehouses.first?.name, "Travel 2024")
        XCTAssertEqual(loaded.warehouses.first?.path, warehouse.path)

        file = store.removeWarehouse(id: id, from: file)
        XCTAssertTrue(file.warehouses.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: clip.path))
    }

    func testOfflineWarehouseStaysInPreference() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rolltag-pref-\(UUID().uuidString)")
        let store = PreferenceStore(homeDirectory: home)
        var file = store.addWarehouse(named: "Missing Disk", path: "/Volumes/DoesNotExistRollTag", to: PreferenceFile.empty)
        XCTAssertFalse(store.isOnline(file.warehouses[0]))
        try store.save(file)
        file = try store.load()
        XCTAssertEqual(file.warehouses.count, 1)
        XCTAssertEqual(file.warehouses[0].name, "Missing Disk")
    }

    func testAIKeysRoundTripAndOldConfigStillLoads() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rolltag-pref-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("rolltag"), withIntermediateDirectories: true)
        let store = PreferenceStore(homeDirectory: home)
        var file = PreferenceFile.empty
        file = store.updateActiveCloudPlatform(.gemini, in: file)
        file = store.updateLocalAIEnabled(true, in: file)
        file = store.updateLocalAIScheme(.qwen2B, in: file)
        file = store.updateAIKey(provider: .gemini, apiKey: "gem-test", model: "gemini-3.5-flash", in: file)
        try store.save(file)
        let loaded = try store.load()
        XCTAssertEqual(loaded.ai.activeCloudPlatform, .gemini)
        XCTAssertTrue(loaded.ai.localAIEnabled)
        XCTAssertEqual(loaded.ai.localAIScheme, .qwen2B)
        XCTAssertEqual(loaded.ai.geminiApiKey, "gem-test")
        XCTAssertEqual(loaded.ai.geminiModel, "gemini-3.5-flash")
        XCTAssertTrue(loaded.ai.hasKey(for: .gemini))
        XCTAssertFalse(loaded.ai.hasKey(for: .openai))

        let legacy = """
        {"version":1,"warehouses":[]}
        """
        try Data(legacy.utf8).write(to: store.configURL)
        let migrated = try store.load()
        XCTAssertEqual(migrated.ai, .empty)
    }

    func testFlatAndNestedConfigSchemaRoundTrip() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rolltag-pref-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("rolltag"), withIntermediateDirectories: true)
        let store = PreferenceStore(homeDirectory: home)

        let flatJSON = """
        {
            "version": 1,
            "warehouses": [],
            "localAIEnabled": false,
            "localAIScheme": "ram_plus",
            "activeCloudPlatform": "openai",
            "openaiApiKey": "sk-test",
            "openaiModel": "gpt-4.1"
        }
        """
        try Data(flatJSON.utf8).write(to: store.configURL)
        let loadedFlat = try store.load()
        XCTAssertFalse(loadedFlat.ai.localAIEnabled)
        XCTAssertEqual(loadedFlat.ai.localAIScheme, .qwen4B)
        XCTAssertEqual(loadedFlat.ai.activeCloudPlatform, .openai)
        XCTAssertEqual(loadedFlat.ai.openaiApiKey, "sk-test")
        XCTAssertEqual(loadedFlat.ai.openaiModel, "gpt-4.1")

        try store.save(loadedFlat)
        let reloaded = try store.load()
        XCTAssertFalse(reloaded.ai.localAIEnabled)
        XCTAssertEqual(reloaded.ai.localAIScheme, .qwen4B)
        XCTAssertEqual(reloaded.ai.activeCloudPlatform, .openai)
        XCTAssertEqual(reloaded.ai.openaiApiKey, "sk-test")
    }

    /// What each stored value becomes, and that a version before Qwen can still read what is written now.
    func testStoredLocalModelIsConverted() throws {
        func decoded(_ fields: String) throws -> AIPreference {
            try JSONDecoder().decode(AIPreference.self, from: Data("{\(fields)}".utf8))
        }
        for (fields, scheme) in [
            ("", LocalAIScheme.qwen4B),
            (#""localAIScheme":"florence2_base""#, .qwen4B),
            (#""localAIScheme":"ram_plus""#, .qwen4B),
            (#""localAIScheme":"something_newer""#, .qwen4B),
            (#""localAIScheme":7"#, .qwen4B),
            // Written by default before there was a choice, so it says nothing about what the user wants.
            (#""localAIScheme":"apple_vision""#, .qwen4B),
            (#""localAIScheme":"apple_vision","localAIModel":"apple_vision""#, .appleVision),
            (#""localAIScheme":"apple_vision","localAIModel":"qwen3_vl_2b""#, .qwen2B),
            (#""localAIScheme":"apple_vision","localAIModel":"ram_plus""#, .qwen4B),
        ] {
            XCTAssertEqual(try decoded(fields).localAIScheme, scheme, fields)
        }

        for scheme in LocalAIScheme.allCases {
            var ai = AIPreference.empty
            ai.localAIScheme = scheme
            ai.setClipSpeed(ClipSpeed(photo: 12, video: 24), of: scheme.defaultModel)
            let data = try JSONEncoder().encode(ai)
            XCTAssertEqual(try JSONDecoder().decode(AIPreference.self, from: data), ai)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(object["localAIScheme"] as? String, "apple_vision")
        }
    }

    /// The first version stored speeds by model name alone, measured with larger pictures and longer answers.
    func testClipSpeedsOfAnEarlierVersionAreNotUsed() throws {
        let model = LocalAIScheme.qwen4B.defaultModel, other = LocalAIScheme.qwen2B.defaultModel
        var ai = try JSONDecoder().decode(AIPreference.self, from: Data(
            #"{"clipSpeeds":{"\#(model)":{"photo":12,"video":24},"\#(other)":{"photo":6}}}"#.utf8
        ))
        XCTAssertNil(ai.clipSpeed(of: model))
        XCTAssertNil(ai.clipSpeed(of: other))
        ai.setClipSpeed(ClipSpeed(photo: 5), of: model)
        ai = try JSONDecoder().decode(AIPreference.self, from: JSONEncoder().encode(ai))
        XCTAssertEqual(ai.clipSpeed(of: model), ClipSpeed(photo: 5))
        XCTAssertNil(ai.clipSpeeds[model], "the old one goes when there is a new one")
        XCTAssertNotNil(ai.clipSpeeds[other])
    }

    /// One value from a newer version must not lose the rest of the settings.
    func testUnknownCloudPlatformKeepsTheOtherSettings() throws {
        for value in [#""claude""#, "7", "null"] {
            let ai = try JSONDecoder().decode(AIPreference.self, from: Data(
                #"{"activeCloudPlatform":\#(value),"geminiApiKey":"k","openaiModel":"m"}"#.utf8
            ))
            XCTAssertEqual(ai.geminiApiKey, "k")
            XCTAssertEqual(ai.openaiModel, "m")
            // Which service was meant is not known, so none is used. No value at all is still the default.
            XCTAssertEqual(ai.activeCloudPlatform, value == "null" ? .gemini : nil)
        }
        let known = try JSONDecoder().decode(AIPreference.self, from: Data(#"{"activeCloudPlatform":"openai"}"#.utf8))
        XCTAssertEqual(known.activeCloudPlatform, .openai)
    }

    func testGlossaryRoundTripAndLegacyConfigStaysEmpty() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rolltag-pref-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("rolltag"), withIntermediateDirectories: true)
        let store = PreferenceStore(homeDirectory: home)
        var file = PreferenceFile.empty
        file.glossary = file.glossary.adding(native: "暱稱", english: "Nickname")!
        file.glossary = file.glossary.adding(native: "品牌", english: "BrandName")!
        try store.save(file)
        let loaded = try store.load()
        XCTAssertEqual(loaded.glossary.pairs.map(\.native), ["暱稱", "品牌"])
        XCTAssertEqual(loaded.glossary.pairs.map(\.english), ["Nickname", "BrandName"])
        XCTAssertEqual(loaded.glossary.counterparts(for: "暱稱"), ["nickname"])
        XCTAssertEqual(loaded.glossary.counterparts(for: "Nickname"), ["暱稱"])
        file.glossary = loaded.glossary.adding(native: "暱稱", english: "Nickname Two")!
        XCTAssertEqual(file.glossary.pairs.count, 2)
        XCTAssertEqual(file.glossary.counterparts(for: "暱稱"), ["nickname two"])
        XCTAssertEqual(file.glossary.counterparts(for: "品牌"), ["brandname"])

        let legacy = """
        {"version":1,"warehouses":[]}
        """
        try Data(legacy.utf8).write(to: store.configURL)
        let migrated = try store.load()
        XCTAssertEqual(migrated.glossary, .empty)
    }

    func testAITaggingExamplesRoundTrip() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rolltag-pref-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("rolltag"), withIntermediateDirectories: true)
        let store = PreferenceStore(homeDirectory: home)
        var file = PreferenceFile.empty
        file.ai.examples = [
            AITaggingExample(
                ai: [AITagRef(category: "nature", value: "ocean")],
                kept: [AITagRef(category: "nature", value: "lake")]
            )
        ]
        try store.save(file)
        let loaded = try store.load()
        XCTAssertEqual(loaded.ai.examples.first?.ai.first?.value, "ocean")
        XCTAssertEqual(loaded.ai.examples.first?.kept.first?.value, "lake")
    }

    func testRecentCustomTagsRoundTripAndLegacyStaysEmpty() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rolltag-pref-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("rolltag"), withIntermediateDirectories: true)
        let store = PreferenceStore(homeDirectory: home)
        var file = PreferenceFile.empty
        file.recentCustomTags = ["小美", "clubmed"]
        try store.save(file)
        let loaded = try store.load()
        XCTAssertEqual(loaded.recentCustomTags, ["小美", "clubmed"])

        let legacy = """
        {"version":1,"warehouses":[]}
        """
        try Data(legacy.utf8).write(to: store.configURL)
        let migrated = try store.load()
        XCTAssertTrue(migrated.recentCustomTags.isEmpty)
        XCTAssertFalse(migrated.invertTwoFingerPan)
    }

    func testPrimaryDisplayIDRoundTripAndLegacyOmitsIt() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rolltag-pref-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("rolltag"), withIntermediateDirectories: true)
        let store = PreferenceStore(homeDirectory: home)
        var file = PreferenceFile.empty
        file.primaryDisplayID = 2_077_750_272
        try store.save(file)
        let loaded = try store.load()
        XCTAssertEqual(loaded.primaryDisplayID, 2_077_750_272)

        let legacy = """
        {"version":1,"warehouses":[]}
        """
        try Data(legacy.utf8).write(to: store.configURL)
        let migrated = try store.load()
        XCTAssertNil(migrated.primaryDisplayID)

        let zero = """
        {"version":1,"warehouses":[],"primaryDisplayID":0}
        """
        try Data(zero.utf8).write(to: store.configURL)
        XCTAssertNil(try store.load().primaryDisplayID)
    }

    func testFontSizeStepRoundTripAndLegacyDefaults() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rolltag-pref-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("rolltag"), withIntermediateDirectories: true)
        let store = PreferenceStore(homeDirectory: home)
        var file = PreferenceFile.empty
        file.fontSizeStep = 2
        try store.save(file)
        XCTAssertEqual(try store.load().fontSizeStep, 2)

        let legacy = """
        {"version":1,"warehouses":[]}
        """
        try Data(legacy.utf8).write(to: store.configURL)
        XCTAssertEqual(try store.load().fontSizeStep, AppFontSize.defaultStep)

        file.fontSizeStep = 99
        try store.save(file)
        XCTAssertEqual(try store.load().fontSizeStep, AppFontSize.maxStep)
    }

    func testInvertTwoFingerPanRoundTrip() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rolltag-pref-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("rolltag"), withIntermediateDirectories: true)
        let store = PreferenceStore(homeDirectory: home)
        var file = PreferenceFile.empty
        file.invertTwoFingerPan = true
        try store.save(file)
        let loaded = try store.load()
        XCTAssertTrue(loaded.invertTwoFingerPan)
    }

    func testDuplicatePathIsNotAddedTwice() {
        let store = PreferenceStore(homeDirectory: FileManager.default.temporaryDirectory)
        var file = store.addWarehouse(named: "A", path: "/tmp/wh", to: .empty)
        file = store.addWarehouse(named: "B", path: "/tmp/wh", to: file)
        XCTAssertEqual(file.warehouses.count, 1)
    }
}
