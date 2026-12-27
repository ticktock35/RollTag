import CoreGraphics
import ImageIO
import XCTest
@testable import RollTag

/// Runs the real model, so it only runs when asked. Needs `TEST_RUNNER_ROLLTAG_QWEN_DATA` (a folder with `samples.json`
/// and `img/`), `TEST_RUNNER_ROLLTAG_QWEN_MODELS` (the models folder), and `TEST_RUNNER_ROLLTAG_QWEN_OUT` (the folder for
/// `<model>.jsonl`, one line per item). `TEST_RUNNER_ROLLTAG_QWEN_ITEMS` is which items by number, such as `21-40`; without
/// it the first 20. `TEST_RUNNER_ROLLTAG_QWEN_RULES` is a file with other rules to try than those of `ClipPrompt`.
/// `TEST_RUNNER_ROLLTAG_QWEN_V1` is a file with the rules of version 1: every item is then also timed with those and
/// pictures of 768 px, right before the real run, so that both see the same Mac.
final class QwenModelTests: XCTestCase {
    struct Sample: Decodable {
        var n: Int
        var id: String
        var video: Bool
        var img: [String]
    }

    private func requireSetting(_ name: String) throws -> URL {
        guard let value = ProcessInfo.processInfo.environment[name], !value.isEmpty else {
            throw XCTSkip("\(name) not set")
        }
        return URL(fileURLWithPath: value)
    }

    private func samples(_ data: URL) throws -> [Sample] {
        let bounds = (ProcessInfo.processInfo.environment["ROLLTAG_QWEN_ITEMS"] ?? "1-20").split(separator: "-").compactMap { Int($0) }
        let items = try XCTUnwrap(bounds.count == 2 && bounds[0] <= bounds[1] ? bounds[0]...bounds[1] : nil)
        return try JSONDecoder().decode([Sample].self, from: Data(contentsOf: data.appendingPathComponent("samples.json")))
            .filter { items.contains($0.n) }
    }

    private func text(_ name: String) throws -> String? {
        try ProcessInfo.processInfo.environment[name].map {
            try String(contentsOfFile: $0, encoding: .utf8).trimmingCharacters(in: .newlines)
        }
    }

    /// Made smaller the way the app does it.
    private func images(
        _ sample: Sample, in data: URL, maxEdge: CGFloat = FrameExtractor.clipMaxEdge
    ) async throws -> [CGImage] {
        var images: [CGImage] = []
        for name in sample.img {
            images += await FrameExtractor.clipImages(url: data.appendingPathComponent("img/\(name)"), maxEdge: maxEdge)
        }
        XCTAssertEqual(images.count, sample.img.count)
        return images
    }

    func testItemsWith4B() async throws { try await run("qwen3-vl-4b-4bit") }
    func testItemsWith2B() async throws { try await run("qwen3-vl-2b-4bit") }

    private func run(_ name: String) async throws {
        let data = try requireSetting("ROLLTAG_QWEN_DATA")
        let model = try requireSetting("ROLLTAG_QWEN_MODELS").appendingPathComponent(name)
        let out = try requireSetting("ROLLTAG_QWEN_OUT").appendingPathComponent("\(name).jsonl")
        let rules = try text("ROLLTAG_QWEN_RULES"), firstRules = try text("ROLLTAG_QWEN_V1")
        let samples = try samples(data)
        // The app does not count the first clip either: it also waits for the model to load.
        if let first = samples.first {
            _ = try await QwenVisionEngine.shared.answer(
                prompt: "Describe this photo.", images: Array(images(first, in: data).prefix(1)), model: model
            )
        }
        var lines = Data()
        var failed: [String] = []
        var peak = 0
        for sample in samples {
            var before: Double?
            var firstAnswer: String?
            if let firstRules {
                let large = try await images(sample, in: data, maxEdge: 768)
                let prompt = ClipPrompt.text(frameCount: large.count).replacingOccurrences(of: ClipPrompt.rules, with: firstRules)
                let start = Date()
                firstAnswer = try await QwenVisionEngine.shared.answer(prompt: prompt, images: large, model: model, maxTokens: 420)
                before = Date().timeIntervalSince(start)
            }
            QwenVisionEngine.resetPeak()
            let images = try await images(sample, in: data)
            let raw = Raw()
            let start = Date()
            var row: [String: Any] = ["n": sample.n, "model": name, "video": sample.video, "size": images.map { [$0.width, $0.height] }]
            do {
                let result = try await ClipDescriber.describe(images, model: model) { prompt, images, folder in
                    let prompt = rules.map { prompt.replacingOccurrences(of: ClipPrompt.rules, with: $0) } ?? prompt
                    let text = try await QwenVisionEngine.shared.answer(prompt: prompt, images: images, model: folder)
                    await raw.add(text)
                    return text
                }
                row["caption_zh"] = result.captionZH
                row["caption_en"] = result.captionEN
                row["setting"] = result.setting.rawValue
                row["tags_zh"] = result.tags.map(\.zh)
                row["tags_en"] = result.tags.map { ClipDescription.english(for: $0.zh) ?? "" }
                row["written"] = result.assignments(catalog: TagCatalog.bundled).map(\.identityKey)
            } catch {
                failed.append("\(sample.n)")
                row["error"] = "\(error)"
            }
            if let before { row["sec_v1"] = before }
            if let firstAnswer { row["raw_v1"] = firstAnswer }
            row["peak"] = QwenVisionEngine.memory.peak
            peak = max(peak, QwenVisionEngine.memory.peak)
            row["sec"] = Date().timeIntervalSince(start)
            row["raw"] = await raw.texts
            lines += try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) + Data("\n".utf8)
            try lines.write(to: out)
        }
        print("QWEN \(name) failed \(failed) memory \(QwenVisionEngine.memory) highest \(peak)")
        await QwenVisionEngine.shared.unload()
        print("QWEN \(name) unloaded \(QwenVisionEngine.memory)")
        XCTAssertEqual(failed, [])
        XCTAssertLessThan(QwenVisionEngine.memory.active, 50_000_000)
    }

    private actor Raw {
        var texts: [String] = []
        func add(_ text: String) { texts.append(text) }
    }

    /// Never two models at once, and the right one answers after each change.
    func testSwitchingModels() async throws {
        let data = try requireSetting("ROLLTAG_QWEN_DATA")
        let models = try requireSetting("ROLLTAG_QWEN_MODELS")
        let sample = try XCTUnwrap(samples(data).first { !$0.video })
        let images = try await images(sample, in: data)
        var active: [Int] = []
        for name in ["qwen3-vl-4b-4bit", "qwen3-vl-2b-4bit", "qwen3-vl-4b-4bit"] {
            QwenVisionEngine.resetPeak()
            let folder = models.appendingPathComponent(name)
            _ = try await ClipDescriber.describe(images, model: folder) {
                try await QwenVisionEngine.shared.answer(prompt: $0, images: $1, model: $2)
            }
            let loaded = await QwenVisionEngine.shared.loadedFolder
            XCTAssertEqual(loaded, folder)
            active.append(QwenVisionEngine.memory.active)
            print("QWEN switch \(name) \(QwenVisionEngine.memory)")
            // Both together are 4.9 GB of weights.
            XCTAssertLessThan(QwenVisionEngine.memory.peak, 4_600_000_000)
        }
        XCTAssertLessThan(active[1], active[0])
        XCTAssertEqual(Double(active[2]), Double(active[0]), accuracy: 50_000_000)

        // Stopping in the middle of an answer.
        let folder = models.appendingPathComponent("qwen3-vl-4b-4bit")
        let task = Task {
            try await QwenVisionEngine.shared.answer(prompt: "Count from 1 to 500.", images: images, model: folder)
        }
        try await Task.sleep(for: .seconds(4))
        let stopped = Date()
        task.cancel()
        let result = await task.result
        print("QWEN cancelled after \(Date().timeIntervalSince(stopped)) s")
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertLessThan(Date().timeIntervalSince(stopped), 5)
        await QwenVisionEngine.shared.unload()
        XCTAssertLessThan(QwenVisionEngine.memory.active, 50_000_000)
    }
}
