import AppKit
import XCTest
@testable import RollTag

final class LocalAITests: XCTestCase {
    func testLocalAISchemesAndProviders() {
        XCTAssertEqual(LocalAIScheme.allCases, [.qwen4B, .qwen2B, .appleVision])
        XCTAssertEqual(LocalAIScheme.retired, [.florence2Base, .ramPlus])
        XCTAssertEqual(LocalAIScheme.standard, .qwen4B)
        XCTAssertEqual(LocalAIScheme.appleVision.rawValue, "apple_vision")
        XCTAssertEqual(LocalAIScheme.florence2Base.rawValue, "florence2_base")
        XCTAssertEqual(LocalAIScheme.ramPlus.rawValue, "ram_plus")

        for scheme in LocalAIScheme.allCases {
            XCTAssertEqual(LocalAIScheme(rawValue: scheme.provider.rawValue), scheme)
            XCTAssertTrue(scheme.provider.isLocal)
            XCTAssertFalse(scheme.provider.needsAPIKey)
            XCTAssertTrue(scheme.provider.supportsFrameTagging)
        }
    }

    /// A models folder of its own for each test: the user's real one is never looked at.
    private var home: URL!
    private var store: LocalAIStore { LocalAIStore(home: home) }

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("rolltag-local-ai-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    private func installDummyModels() throws {
        for name in ["florence2", "ram_plus"] {
            let folder = home.appendingPathComponent("models/\(name)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 0xAA, count: 1_200_000).write(to: folder.appendingPathComponent("model.onnx"))
        }
    }

    func testLocalAIStorePathsAndInstallation() throws {
        XCTAssertEqual(store.modelsRoot.path, home.appendingPathComponent("models").path)
        XCTAssertEqual(LocalAIStore.knownModels.map(\.folderName), ["florence2", "ram_plus", "qwen3-vl-4b-4bit", "qwen3-vl-2b-4bit"])

        // Apple Vision is native, always installed
        XCTAssertTrue(store.isInstalled(scheme: .appleVision))
        XCTAssertNil(LocalAIStore.spec(for: .appleVision))
        XCTAssertEqual(LocalAIStore.modelSizeString(for: .appleVision), "0 GB")

        // Both Qwen models come from a fixed revision, and every file is checked.
        for (scheme, size) in [(LocalAIScheme.qwen4B, "~3.11 GB"), (.qwen2B, "~1.79 GB")] {
            let download = try XCTUnwrap(LocalAIStore.spec(for: scheme)?.download)
            XCTAssertEqual(LocalAIStore.modelSizeString(for: scheme), size)
            XCTAssertEqual(download.revision.count, 40)
            XCTAssertTrue(download.files.contains { $0.path == "model.safetensors" })
            XCTAssertTrue(download.files.allSatisfy { $0.sha256.count == 64 && $0.bytes > 0 })
            XCTAssertEqual(Set(download.files.map(\.partialPath)).count, download.files.count)
            XCTAssertEqual(
                download.url(for: download.files[0]).absoluteString,
                "https://huggingface.co/\(download.repository)/resolve/\(download.revision)/\(download.files[0].path)"
            )
        }

        // Retired models can be found and deleted, not downloaded.
        XCTAssertEqual(LocalAIStore.spec(for: .florence2Base)?.requiredFiles, ["model.onnx"])
        XCTAssertNil(LocalAIStore.spec(for: .florence2Base)?.download)
        XCTAssertEqual(LocalAIStore.spec(for: .ramPlus)?.requiredFiles, ["model.onnx"])
        XCTAssertNil(LocalAIStore.spec(for: .ramPlus)?.download)

        XCTAssertFalse(store.isInstalled(scheme: .florence2Base))
        try installDummyModels()
        XCTAssertTrue(store.isInstalled(scheme: .florence2Base))
        XCTAssertEqual(store.status().installedBytes, [.florence2Base: 1_200_000, .ramPlus: 1_200_000])
    }

    func testTaggingRoutesOptions() {
        var pref = AIPreference()
        pref.localAIEnabled = true
        pref.localAIScheme = .qwen2B
        pref.openaiApiKey = "sk-test"
        pref.openaiModel = "gpt-4.1-mini"

        // Default: the chosen local model first, then OpenAI
        let defaultRoutes = pref.taggingRoutes()
        XCTAssertEqual(defaultRoutes.count, 2)
        XCTAssertEqual(defaultRoutes[0].provider, .qwen2B)
        XCTAssertEqual(defaultRoutes[1].provider, .openai)

        // Override local scheme to Apple Vision
        let overridden = pref.taggingRoutes(overrideLocalScheme: .appleVision)
        XCTAssertEqual(overridden.count, 2)
        XCTAssertEqual(overridden[0].provider, .appleVision)
        XCTAssertEqual(overridden[1].provider, .openai)

        // Skip local AI: only cloud routes
        let skipped = pref.taggingRoutes(skipLocalAI: true)
        XCTAssertEqual(skipped.count, 1)
        XCTAssertEqual(skipped[0].provider, .openai)
    }

    func testLocalAIInstallerCancel() async {
        let installer = LocalAIInstaller(fetch: { _, _, _, _ in throw CancellationError() })
        await installer.cancel(scheme: .qwen4B)
        let isDownloading = await installer.isDownloading(scheme: .qwen4B)
        XCTAssertFalse(isDownloading)
    }

    func testCleanupLegacyJoyTagRemovesFolders() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("rolltag-test-\(UUID().uuidString)")
        let joytagDir = tempDir.appendingPathComponent("joytag")
        let modelsJoytagDir = tempDir.appendingPathComponent("models/joytag")

        try FileManager.default.createDirectory(at: joytagDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: modelsJoytagDir, withIntermediateDirectories: true)

        try Data("dummy".utf8).write(to: joytagDir.appendingPathComponent("model.onnx"))
        try Data("dummy".utf8).write(to: modelsJoytagDir.appendingPathComponent("model.onnx"))

        XCTAssertTrue(FileManager.default.fileExists(atPath: joytagDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: modelsJoytagDir.path))

        LocalAIStore(home: tempDir).cleanupLegacyJoyTag()

        XCTAssertFalse(FileManager.default.fileExists(atPath: joytagDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelsJoytagDir.path))

        try? FileManager.default.removeItem(at: tempDir)
    }

    func testLocalAIEngineAppleVisionSuggestsTags() async throws {
        let image = NSImage(size: NSSize(width: 64, height: 64))
        image.lockFocus()
        NSColor.blue.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 64, height: 64)).fill()
        image.unlockFocus()
        let tiff = image.tiffRepresentation
        let rep = tiff.flatMap { NSBitmapImageRep(data: $0) }
        let jpegData = try XCTUnwrap(rep?.representation(using: .jpeg, properties: [.compressionFactor: 0.8]))

        let result = try await LocalAIEngine.shared.suggest(
            scheme: .appleVision,
            frames: [jpegData],
            catalog: TagCatalog.bundled
        )

        XCTAssertEqual(result["provider"] as? String, AIProvider.appleVision.rawValue)
        XCTAssertEqual(result["model"] as? String, LocalAIScheme.appleVision.rawValue)
        let tags = result["tags"] as? [[String: String]]
        let keywords = result["keywords"] as? [String]
        XCTAssertNotNil(tags)
        XCTAssertNotNil(keywords)
        XCTAssertTrue(tags?.contains(where: { $0["category"] == "people" }) == true)
        XCTAssertTrue(keywords?.contains("no people") == true)
    }

    func testLocalAIEngineEmptyFramesThrows() async {
        do {
            _ = try await LocalAIEngine.shared.suggest(
                scheme: .appleVision,
                frames: [],
                catalog: TagCatalog.bundled
            )
            XCTFail("Expected missingFrames error")
        } catch let error as AITagError {
            if case .missingFrames = error {
                // Expected
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    /// The engine only reports detections: Qwen and the retired models have no tags here, real or made up.
    func testLocalAIEngineOnlyRunsAppleVision() async {
        for scheme in [LocalAIScheme.qwen4B, .qwen2B, .florence2Base, .ramPlus] {
            do {
                _ = try await LocalAIEngine.shared.suggest(
                    scheme: scheme, frames: [Data([0xFF, 0xD8, 0xFF, 0xE0])], catalog: TagCatalog.bundled
                )
                XCTFail("expected an error for \(scheme)")
            } catch {
                XCTAssertEqual(error as? AITagError, .unsupportedProvider)
            }
        }
    }

    func testAppleVisionAddsNothingItDidNotDetect() async throws {
        let image = NSImage(size: NSSize(width: 64, height: 64))
        image.lockFocus()
        NSColor(red: 0.05, green: 0.02, blue: 0.02, alpha: 1).setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 64, height: 64)).fill()
        image.unlockFocus()
        let rep = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        let jpeg = try XCTUnwrap(rep.representation(using: .jpeg, properties: [:]))
        let result = try await LocalAIEngine.shared.suggest(scheme: .appleVision, frames: [jpeg], catalog: TagCatalog.bundled)
        let categories = Set(try XCTUnwrap(result["tags"] as? [[String: String]]).compactMap { $0["category"] })
        // A dark, empty, reddish picture used to become "wide shot", "night" and "warm lighting".
        XCTAssertTrue(categories.isDisjoint(with: ["shot", "time", "mood", "style"]), "\(result)")
        let keywords = try XCTUnwrap(result["keywords"] as? [String])
        XCTAssertTrue(Set(keywords).isDisjoint(with: ["wide shot", "night", "warm lighting"]), "\(keywords)")
    }

    /// Unreadable frames say nothing, not "no people".
    func testAppleVisionWithoutReadableFramesThrows() async {
        do {
            _ = try await LocalAIEngine.shared.suggest(scheme: .appleVision, frames: [Data([1, 2])], catalog: TagCatalog.bundled)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? AITagError, .missingFrames)
        }
    }

    func testPortraitPhotoDoesNotGetDistantOrWideTag() async throws {
        let photoPath = "/Volumes/Finland/Finland/March_07_08_Taipei_ICN_Helsinki/ZVE10II/100MSDCF/DSC00264.HIF"
        guard FileManager.default.fileExists(atPath: photoPath) else {
            // Optional integration test if external volume is mounted
            return
        }
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: photoPath) as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else {
            return
        }

        // Test Apple Vision on portrait photo
        let result = try await LocalAIEngine.shared.suggest(
            scheme: .appleVision,
            frames: [jpegData],
            catalog: TagCatalog.bundled
        )
        let tags = try XCTUnwrap(result["tags"] as? [[String: String]])
        let keywords = try XCTUnwrap(result["keywords"] as? [String])

        // One person; framing and age are not something Vision detects.
        XCTAssertTrue(tags.contains(where: { $0["category"] == "people" && $0["value"] == "one" }))
        XCTAssertFalse(tags.contains(where: { $0["category"] == "people" && $0["value"] == "adult" }))
        XCTAssertFalse(tags.contains(where: { $0["category"] == "people" && $0["value"] == "distant" }))
        XCTAssertFalse(tags.contains(where: { $0["category"] == "shot" }))
        XCTAssertTrue(keywords.contains("one person"))
    }

    func testAdultWithSunglassesNotClassifiedAsChildOrDistant() async throws {
        let photoPath = "/Volumes/Finland/Finland/March_10_芬蘭堡/ZVE10II/DCIM/DSC00322.HIF"
        guard FileManager.default.fileExists(atPath: photoPath) else { return }
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: photoPath) as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else { return }

        let result = try await LocalAIEngine.shared.suggest(
            scheme: .appleVision,
            frames: [jpegData],
            catalog: TagCatalog.bundled
        )
        let tags = try XCTUnwrap(result["tags"] as? [[String: String]])
        let keywords = try XCTUnwrap(result["keywords"] as? [String])

        print("=== DSC00322 Tags: \(tags.map { "\($0["category"] ?? "")/\($0["value"] ?? "")" })")
        print("=== DSC00322 Keywords: \(keywords)")

        // Age is not guessed
        XCTAssertFalse(tags.contains(where: { $0["category"] == "people" && $0["value"] == "adult" }))
        XCTAssertFalse(tags.contains(where: { $0["category"] == "people" && $0["value"] == "child" }))

        XCTAssertFalse(tags.contains(where: { $0["category"] == "people" && $0["value"] == "distant" }))

        XCTAssertFalse(keywords.contains("optical equipment"))
    }

    func testPersonStandingInSnowNotClassifiedAsNoPeople() async throws {
        let photoPath = "/Volumes/Finland/Finland/March_09_Helsinka/ZVE10II/100MSDCF/DSC00288.HIF"
        guard FileManager.default.fileExists(atPath: photoPath) else { return }
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: photoPath) as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else { return }

        // Test VisionFrameAnalyzer.observe
        let observation = await VisionFrameAnalyzer.observe(frames: [jpegData])
        XCTAssertEqual(observation.people, "one")
        XCTAssertEqual(observation.peopleCount, 1)

        // Test LocalAIEngine.suggest
        let result = try await LocalAIEngine.shared.suggest(
            scheme: .appleVision,
            frames: [jpegData],
            catalog: TagCatalog.bundled
        )
        let tags = try XCTUnwrap(result["tags"] as? [[String: String]])
        let keywords = try XCTUnwrap(result["keywords"] as? [String])

        print("=== DSC00288 Tags: \(tags.map { "\($0["category"] ?? "")/\($0["value"] ?? "")" })")
        print("=== DSC00288 Keywords: \(keywords)")

        // Must detect one person, NOT no people
        XCTAssertTrue(tags.contains(where: { $0["category"] == "people" && $0["value"] == "one" }))
        XCTAssertFalse(tags.contains(where: { $0["category"] == "people" && $0["value"] == "none" }))
        XCTAssertFalse(keywords.contains("no people"))
        XCTAssertTrue(keywords.contains("one person"))
    }
}
