import CoreGraphics
import CoreImage
import Foundation
import MLX
import MLXLMCommon
import MLXVLM

/// Runs a Qwen3-VL checkpoint from a local folder. Holds at most one model: asking for another folder lets go of the
/// first one before loading. Calls are answered one after the other, never on the main actor.
actor QwenVisionEngine {
    static let shared = QwenVisionEngine()

    /// An answer takes about 90 tokens, a long one 150. Longer than this, the model is repeating itself.
    static let maxTokens = 300
    /// Buffers MLX may keep for reuse. Without a limit it keeps everything it ever allocated.
    private static let cacheLimit = 256 * 1024 * 1024

    private var loaded: (folder: URL, container: ModelContainer)?
    /// Raised by `unload`, so a model that was loading meanwhile is not kept.
    private var generation = 0
    private var last: Task<Void, Never>?
    private var pressure: DispatchSourceMemoryPressure?

    var loadedFolder: URL? { loaded?.folder }

    /// Memory MLX holds right now and at most since the last `resetPeak`.
    static var memory: (active: Int, cache: Int, peak: Int) {
        (Memory.activeMemory, Memory.cacheMemory, Memory.peakMemory)
    }

    static func resetPeak() { Memory.peakMemory = 0 }

    /// The model's whole answer. Images come first, then the prompt; several images are frames of one clip.
    func answer(
        prompt: String, images: [CGImage], model folder: URL, maxTokens: Int = maxTokens
    ) async throws -> String {
        let previous = last
        let task = Task { [weak self] () async throws -> String in
            await previous?.value
            try Task.checkCancellation()
            guard let self else { throw CancellationError() }
            return try await self.run(prompt: prompt, images: images, model: folder, maxTokens: maxTokens)
        }
        last = Task { _ = await task.result }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Lets go of the model. A running answer finishes first; its memory is returned when it does.
    func unload() {
        generation += 1
        loaded = nil
        Memory.clearCache()
    }

    private func run(prompt: String, images: [CGImage], model folder: URL, maxTokens: Int) async throws -> String {
        watchMemoryPressure()
        let container = try await container(for: folder)
        defer { Memory.clearCache() }
        let input = UserInput(prompt: prompt, images: images.map { .init(source: .ciImage(CIImage(cgImage: $0))) })
        return try await container.perform(values: input) { context, input in
            let prepared = try await context.processor.prepare(input: input)
            try Task.checkCancellation()
            let iterator = try TokenIterator(
                input: prepared, model: context.model,
                parameters: GenerateParameters(maxTokens: maxTokens, temperature: 0)
            )
            let (stream, task) = generateTokenTask(
                promptTokenCount: prepared.text.tokens.size,
                modelConfiguration: context.configuration,
                tokenizer: context.tokenizer,
                iterator: iterator
            )
            var ids: [Int] = []
            await withTaskCancellationHandler {
                for await item in stream {
                    if let token = item.token { ids.append(token) }
                }
                await task.value
            } onCancel: {
                task.cancel()
            }
            try Task.checkCancellation()
            return context.tokenizer.decode(tokenIds: ids, skipSpecialTokens: true)
        }
    }

    private func container(for folder: URL) async throws -> ModelContainer {
        if let loaded, loaded.folder == folder { return loaded.container }
        unload()
        Memory.cacheLimit = Self.cacheLimit
        let wanted = generation
        let container = try await VLMModelFactory.shared.loadContainer(from: folder, using: QwenTokenizerLoader())
        try Task.checkCancellation()
        if generation == wanted { loaded = (folder, container) }
        return container
    }

    /// Short of memory: return what is only kept for speed, then the model itself. The next clip loads it again.
    private func watchMemoryPressure() {
        guard pressure == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical])
        source.setEventHandler { [weak self, weak source] in
            guard let self, let event = source?.data else { return }
            if event.contains(.critical) {
                Task { await self.unload() }
            } else {
                Memory.clearCache()
            }
        }
        source.activate()
        pressure = source
    }
}
