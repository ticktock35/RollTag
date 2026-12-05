import AVFoundation
import Foundation
import Observation

/// Peak waveform of a clip's first audio track, spread over the clip's whole duration.
/// `peaks[i]` is the loudest sample in bin `i`, normalised so the clip's loudest bin is 255.
struct AudioWaveform: Equatable, Sendable {
    var peaks: [UInt8]
    /// Seconds the bins span (the asset duration, so x lines up with the player's timeline).
    var duration: Double

    var binCount: Int { peaks.count }
    var isSilent: Bool { !peaks.contains { $0 > 0 } }

    func level(at index: Int) -> Float {
        guard peaks.indices.contains(index) else { return 0 }
        return Float(peaks[index]) / 255
    }
}

/// Source file identity used to invalidate the disk cache.
struct WaveformSourceStamp: Hashable, Sendable {
    var size: Int64
    /// Modification time, seconds since 1970.
    var modified: Double

    static func of(_ url: URL) -> WaveformSourceStamp? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize
        else { return nil }
        return WaveformSourceStamp(
            size: Int64(size),
            modified: values.contentModificationDate?.timeIntervalSince1970 ?? 0
        )
    }
}

/// Reduces a stream of per-frame magnitudes to a fixed number of peak bins.
struct WaveformBinReducer {
    let binCount: Int
    let expectedFrames: Int
    /// Media frame of the first sample added (a track that starts later than the asset).
    let startFrame: Int
    private(set) var framesSeen = 0
    private var bins: [Float]

    /// - Parameters:
    ///   - binCount: bins wanted. Clamped to `expectedFrames` so no bin is left without samples.
    ///   - expectedFrames: frames the whole duration holds; frame `n` goes to bin `n * binCount / expectedFrames`.
    ///   - startFrame: media frame where the first added sample sits.
    init(binCount: Int, expectedFrames: Int, startFrame: Int = 0) {
        let frames = max(expectedFrames, 1)
        self.expectedFrames = frames
        self.startFrame = max(startFrame, 0)
        self.binCount = max(1, min(binCount, frames))
        bins = Array(repeating: 0, count: self.binCount)
    }

    /// Interleaved float samples; each frame counts as its loudest channel.
    mutating func add(interleaved samples: UnsafeBufferPointer<Float>, channels: Int) {
        let channels = max(channels, 1)
        let frames = samples.count / channels
        guard frames > 0 else { return }
        let position = startFrame + framesSeen
        var frame = 0
        while frame < frames {
            let bin = binIndex(forFrame: position + frame)
            // Frames until the next bin starts, so the inner loop has no per-sample division.
            let nextBinStart = bin + 1 >= binCount
                ? Int.max
                : Int((Int64(bin + 1) * Int64(expectedFrames) + Int64(binCount) - 1) / Int64(binCount))
            let end = min(frames, max(nextBinStart - position, frame + 1))
            var peak = bins[bin]
            var index = frame * channels
            let stop = end * channels
            while index < stop {
                let value = abs(samples[index])
                if value > peak { peak = value }
                index += 1
            }
            bins[bin] = peak
            frame = end
        }
        framesSeen += frames
    }

    mutating func add(_ samples: [Float], channels: Int = 1) {
        samples.withUnsafeBufferPointer { add(interleaved: $0, channels: channels) }
    }

    func binIndex(forFrame frame: Int) -> Int {
        let raw = Int(Int64(frame) * Int64(binCount) / Int64(expectedFrames))
        return min(max(raw, 0), binCount - 1)
    }

    /// Peaks normalised to 0…255. A clip whose loudest sample is below about −80 dBFS counts as silent.
    func normalized() -> [UInt8] {
        let loudest = bins.max() ?? 0
        guard loudest >= AudioWaveformService.silenceFloor else {
            return Array(repeating: 0, count: binCount)
        }
        return bins.map { UInt8((min($0 / loudest, 1) * 255).rounded()) }
    }

    static func reduce(_ samples: [Float], binCount: Int, channels: Int = 1) -> [UInt8] {
        var reducer = WaveformBinReducer(binCount: binCount, expectedFrames: samples.count / max(channels, 1))
        reducer.add(samples, channels: channels)
        return reducer.normalized()
    }
}

enum AudioWaveformService {
    static let binCount = 1500
    /// Decoded at a low rate: enough for a 40 pt strip, and far less work than 48 kHz.
    static let analysisSampleRate = 8000.0
    static let silenceFloor: Float = 0.0001

    /// Wait this long after a clip is selected before decoding it, so arrowing through the grid does not
    /// start and cancel a decode per clip. Cached waveforms show at once.
    static let decodeDebounce: Duration = .milliseconds(300)

    enum Failure: Error {
        case readerFailed
        case cancelled
    }

    static func decodeDelay(isCached: Bool) -> Duration {
        isCached ? .zero : decodeDebounce
    }

    /// Frames in `seconds` at `rate`, safe for non-finite or absurd input (at most ~3 days at 8 kHz × 1000).
    static func frameCount(seconds: Double, rate: Double) -> Int {
        let value = (seconds * rate).rounded(.up)
        guard value.isFinite, value > 0 else { return 0 }
        return Int(min(value, 2_000_000_000_000))
    }

    /// Whether the file has an audio track at all. Reads only the container header.
    static func hasAudioTrack(url: URL) async -> Bool {
        let tracks = try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
        return tracks?.isEmpty == false
    }

    /// `nil` when the file has no audio track.
    static func generate(
        url: URL,
        binCount: Int = binCount,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async throws -> AudioWaveform? {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return nil }
        let assetDuration = try await asset.load(.duration).seconds
        let trackRange = try await track.load(.timeRange)
        let trackEnd = (trackRange.start + trackRange.duration).seconds
        let duration = [assetDuration, trackEnd].filter { $0.isFinite && $0 > 0 }.max() ?? 0
        guard duration > 0 else { return nil }
        let trackStart = trackRange.start.seconds
        if isCancelled() { throw Failure.cancelled }
        return try await Task.detached(priority: .utility) {
            try read(
                asset: asset,
                track: track,
                duration: duration,
                trackStart: trackStart.isFinite ? max(trackStart, 0) : 0,
                binCount: binCount,
                isCancelled: isCancelled
            )
        }.value
    }

    private static func read(
        asset: AVAsset,
        track: AVAssetTrack,
        duration: Double,
        trackStart: Double,
        binCount: Int,
        isCancelled: () -> Bool
    ) throws -> AudioWaveform {
        let pcm: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        var downsampled = pcm
        downsampled[AVSampleRateKey] = analysisSampleRate
        downsampled[AVNumberOfChannelsKey] = 1
        // 8 kHz mono first; if the decoder refuses, the track's own rate and channels
        // (frames still reduce to their loudest channel).
        var started: (AVAssetReader, AVAssetReaderTrackOutput)?
        for settings in [downsampled, pcm] {
            let candidate = try AVAssetReader(asset: asset)
            let trackOutput = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            trackOutput.alwaysCopiesSampleData = false
            guard candidate.canAdd(trackOutput) else { continue }
            candidate.add(trackOutput)
            if candidate.startReading() {
                started = (candidate, trackOutput)
                break
            }
        }
        guard let (reader, output) = started else { throw Failure.readerFailed }
        defer {
            if reader.status == .reading { reader.cancelReading() }
        }

        var reducer: WaveformBinReducer?
        var scratch: [Float] = []
        while true {
            if isCancelled() {
                reader.cancelReading()
                throw Failure.cancelled
            }
            let done: Bool = autoreleasepool {
                guard let buffer = output.copyNextSampleBuffer() else { return true }
                guard let block = CMSampleBufferGetDataBuffer(buffer),
                      let format = CMSampleBufferGetFormatDescription(buffer),
                      let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee
                else { return false }
                let channels = Int(max(asbd.mChannelsPerFrame, 1))
                if reducer == nil {
                    let sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : analysisSampleRate
                    // Bins follow media time: a track that starts after 0 begins at its own offset.
                    reducer = WaveformBinReducer(
                        binCount: binCount,
                        expectedFrames: frameCount(seconds: duration, rate: sampleRate),
                        startFrame: frameCount(seconds: trackStart, rate: sampleRate)
                    )
                }
                let length = CMBlockBufferGetDataLength(block)
                let count = length / MemoryLayout<Float>.size
                guard count > 0 else { return false }
                if scratch.count < count {
                    scratch = Array(repeating: 0, count: count)
                }
                let status = scratch.withUnsafeMutableBytes { raw in
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size, destination: raw.baseAddress!)
                }
                guard status == kCMBlockBufferNoErr else { return false }
                scratch.withUnsafeBufferPointer { all in
                    reducer?.add(interleaved: UnsafeBufferPointer(rebasing: all[0..<count]), channels: channels)
                }
                return false
            }
            if done { break }
        }
        if reader.status == .failed { throw Failure.readerFailed }
        let peaks = reducer?.normalized()
            ?? Array(repeating: 0, count: max(1, min(binCount, frameCount(seconds: duration, rate: analysisSampleRate))))
        return AudioWaveform(peaks: peaks, duration: duration)
    }

    /// Memory cache, then `.rolltag/waveforms`. Nil when neither has a current waveform (or the file is gone).
    static func cached(_ request: AudioWaveformRequest) async -> AudioWaveform? {
        guard request.kind != .image else { return nil }
        guard let stamp = await stamp(of: request.url) else { return nil }
        return await cached(request, stamp: stamp)
    }

    private static func stamp(of url: URL) async -> WaveformSourceStamp? {
        await Task.detached(priority: .utility) { WaveformSourceStamp.of(url) }.value
    }

    private static func cached(_ request: AudioWaveformRequest, stamp: WaveformSourceStamp) async -> AudioWaveform? {
        if let hit = AudioWaveformMemoryCache.shared.waveform(for: request.footageID, stamp: stamp) {
            return hit
        }
        let cacheFile = AudioWaveformCache.fileURL(warehouseRoot: request.warehouseRoot, footageID: request.footageID)
        let fromDisk = await Task.detached(priority: .utility) {
            AudioWaveformCache.read(at: cacheFile, expecting: stamp)
        }.value
        if let fromDisk {
            AudioWaveformMemoryCache.shared.insert(fromDisk, for: request.footageID, stamp: stamp)
        }
        return fromDisk
    }

    /// Memory cache, then `.rolltag/waveforms`, then a decode (written back when the warehouse allows).
    /// Callers asking for the same clip and file version share one decode; cancelling one caller only stops
    /// the decode when nobody else is waiting for it.
    static func load(
        _ request: AudioWaveformRequest,
        inflight: AudioWaveformInflight = .shared
    ) async -> AudioWaveform? {
        guard request.kind != .image else { return nil }
        guard let stamp = await stamp(of: request.url) else { return nil }
        if let hit = await cached(request, stamp: stamp) { return hit }
        if Task.isCancelled { return nil }
        let key = AudioWaveformInflight.Key(footageID: request.footageID, stamp: stamp)
        let (token, task) = await inflight.acquire(key) { flag in
            guard let generated = try? await generate(url: request.url, isCancelled: { flag.isSet }),
                  !flag.isSet
            else { return nil }
            AudioWaveformMemoryCache.shared.insert(generated, for: request.footageID, stamp: stamp)
            AudioWaveformCache.write(generated, stamp: stamp, footageID: request.footageID, warehouseRoot: request.warehouseRoot)
            return generated
        }
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { await inflight.release(key, token: token) }
        }
        await inflight.release(key, token: token)
        return Task.isCancelled ? nil : result
    }
}

/// Decodes in flight, so the player and the trim window wait on the same one.
actor AudioWaveformInflight {
    static let shared = AudioWaveformInflight()

    struct Key: Hashable, Sendable {
        var footageID: UUID
        var stamp: WaveformSourceStamp
    }

    private struct Entry {
        var token: UUID
        var task: Task<AudioWaveform?, Never>
        var flag: WaveformCancelFlag
        /// Callers that have not released yet.
        var holders: Set<UUID>
    }

    private var entries: [Key: Entry] = [:]
    /// Decodes started, for tests.
    private(set) var startedCount = 0

    var runningCount: Int { entries.count }

    /// Joins the running decode for `key`, or starts one. Returns a token to pass to `release`.
    func acquire(
        _ key: Key,
        start: @escaping @Sendable (WaveformCancelFlag) async -> AudioWaveform?
    ) -> (UUID, Task<AudioWaveform?, Never>) {
        let holder = UUID()
        if var entry = entries[key], !entry.flag.isSet {
            entry.holders.insert(holder)
            entries[key] = entry
            return (holder, entry.task)
        }
        let flag = WaveformCancelFlag()
        let token = UUID()
        startedCount += 1
        let task = Task.detached(priority: .utility) { await start(flag) }
        entries[key] = Entry(token: token, task: task, flag: flag, holders: [holder])
        Task { [weak self] in
            _ = await task.value
            await self?.finished(key, token: token)
        }
        return (holder, task)
    }

    /// One caller stops waiting. The last one to leave cancels the decode. Releasing twice is a no-op.
    func release(_ key: Key, token holder: UUID) {
        guard var entry = entries[key], entry.holders.remove(holder) != nil else { return }
        if entry.holders.isEmpty {
            entry.flag.set()
            entries[key] = nil
        } else {
            entries[key] = entry
        }
    }

    private func finished(_ key: Key, token: UUID) {
        if entries[key]?.token == token {
            entries[key] = nil
        }
    }
}

/// `.rolltag/waveforms/<footageID>.bin`
///
/// Layout (little-endian): "RTWF", version UInt8 (1), 3 reserved bytes, bin count UInt32, source size Int64,
/// source mtime Float64, duration Float64 (36-byte header), then one UInt8 peak per bin.
enum AudioWaveformCache {
    static let magic: [UInt8] = Array("RTWF".utf8)
    static let version: UInt8 = 1
    static let headerSize = 36
    static let maxBins = 100_000

    static func directory(warehouseRoot: URL) -> URL {
        warehouseRoot
            .appendingPathComponent(MediaConstants.rolltagDirectory)
            .appendingPathComponent(MediaConstants.waveformsDirectory)
    }

    static func fileURL(warehouseRoot: URL, footageID: UUID) -> URL {
        directory(warehouseRoot: warehouseRoot).appendingPathComponent("\(footageID.uuidString).bin")
    }

    static func encode(_ waveform: AudioWaveform, stamp: WaveformSourceStamp) -> Data {
        var data = Data(capacity: headerSize + waveform.peaks.count)
        data.append(contentsOf: magic)
        data.append(version)
        data.append(contentsOf: [0, 0, 0])
        append(UInt32(waveform.peaks.count), to: &data)
        append(UInt64(bitPattern: stamp.size), to: &data)
        append(stamp.modified.bitPattern, to: &data)
        append(waveform.duration.bitPattern, to: &data)
        data.append(contentsOf: waveform.peaks)
        return data
    }

    static func decode(_ data: Data) -> (waveform: AudioWaveform, stamp: WaveformSourceStamp)? {
        let bytes = [UInt8](data)
        guard bytes.count >= headerSize, Array(bytes[0..<4]) == magic, bytes[4] == version else { return nil }
        let count = Int(readUInt(bytes, at: 8, width: 4))
        guard count > 0, count <= maxBins, bytes.count == headerSize + count else { return nil }
        let size = Int64(bitPattern: readUInt(bytes, at: 12, width: 8))
        let modified = Double(bitPattern: readUInt(bytes, at: 20, width: 8))
        let duration = Double(bitPattern: readUInt(bytes, at: 28, width: 8))
        guard duration.isFinite, duration >= 0 else { return nil }
        return (
            AudioWaveform(peaks: Array(bytes[headerSize...]), duration: duration),
            WaveformSourceStamp(size: size, modified: modified)
        )
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    private static func readUInt(_ bytes: [UInt8], at offset: Int, width: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<width {
            value |= UInt64(bytes[offset + index]) << (8 * UInt64(index))
        }
        return value
    }

    static func read(at url: URL, expecting stamp: WaveformSourceStamp) -> AudioWaveform? {
        // Never pull a stray huge file into memory.
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              size >= headerSize, size <= headerSize + maxBins
        else { return nil }
        guard let data = try? Data(contentsOf: url), let decoded = decode(data), decoded.stamp == stamp else {
            return nil
        }
        return decoded.waveform
    }

    /// Never writes into a warehouse being ejected, and never recreates `.rolltag` when the root is gone.
    static func write(_ waveform: AudioWaveform, stamp: WaveformSourceStamp, footageID: UUID, warehouseRoot: URL) {
        let file = fileURL(warehouseRoot: warehouseRoot, footageID: footageID)
        guard ThumbnailWriteGate.shared.allowsWrite(to: file) else { return }
        guard let sidecar = try? WarehouseSidecar.prepareDirectory(root: warehouseRoot) else { return }
        let folder = sidecar.appendingPathComponent(MediaConstants.waveformsDirectory)
        let fm = FileManager.default
        if !fm.fileExists(atPath: folder.path) {
            guard (try? fm.createDirectory(at: folder, withIntermediateDirectories: false)) != nil else { return }
        }
        try? encode(waveform, stamp: stamp).write(to: file, options: .atomic)
    }

    /// Same rule as `ThumbnailService.sweepOrphanThumbnails`: keep only waveforms of available footage.
    static func sweepOrphans(warehouseRoot: URL, keep: Set<UUID>) {
        let folder = directory(warehouseRoot: warehouseRoot)
        guard ThumbnailWriteGate.shared.allowsWrite(to: folder) else { return }
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            return
        }
        for file in files where file.pathExtension.lowercased() == "bin" {
            let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent)
            if id == nil || !keep.contains(id!) {
                guard ThumbnailWriteGate.shared.allowsWrite(to: file) else { return }
                try? FileManager.default.removeItem(at: file)
                if let id { AudioWaveformMemoryCache.shared.remove(id) }
            }
        }
    }

    static func remove(footageID: UUID, warehouseRoot: URL) {
        AudioWaveformMemoryCache.shared.remove(footageID)
        let file = fileURL(warehouseRoot: warehouseRoot, footageID: footageID)
        guard ThumbnailWriteGate.shared.allowsWrite(to: file) else { return }
        try? FileManager.default.removeItem(at: file)
    }
}

/// LRU of the last few clips' waveforms, keyed by footage ID and checked against the source stamp.
final class AudioWaveformMemoryCache: @unchecked Sendable {
    static let shared = AudioWaveformMemoryCache()

    let capacity: Int
    private let lock = NSLock()
    private var entries: [UUID: (stamp: WaveformSourceStamp, waveform: AudioWaveform)] = [:]
    private var order: [UUID] = []

    init(capacity: Int = 24) {
        self.capacity = max(capacity, 1)
    }

    func waveform(for id: UUID, stamp: WaveformSourceStamp) -> AudioWaveform? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[id] else { return nil }
        guard entry.stamp == stamp else {
            entries[id] = nil
            order.removeAll { $0 == id }
            return nil
        }
        touch(id)
        return entry.waveform
    }

    func insert(_ waveform: AudioWaveform, for id: UUID, stamp: WaveformSourceStamp) {
        lock.lock()
        defer { lock.unlock() }
        entries[id] = (stamp, waveform)
        touch(id)
        while order.count > capacity {
            let evicted = order.removeFirst()
            entries[evicted] = nil
        }
    }

    func remove(_ id: UUID) {
        lock.lock()
        entries[id] = nil
        order.removeAll { $0 == id }
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    private func touch(_ id: UUID) {
        order.removeAll { $0 == id }
        order.append(id)
    }
}

/// What the player wants a waveform for.
struct AudioWaveformRequest: Equatable, Sendable {
    var footageID: UUID
    var url: URL
    var kind: MediaKind
    var warehouseRoot: URL
}

/// One shared loader for every scrub bar (pane, fullscreen, second screen). Switching clips cancels the
/// previous load; asking again for the clip already shown is a no-op.
///
/// Order for a new clip: cached waveform → shown at once. Otherwise wait `decodeDebounce` (the user may be
/// arrowing past), then check the file has an audio track; only then show the placeholder row and decode.
/// A clip without sound never inserts the row, so the bar does not jump.
@MainActor
@Observable
final class AudioWaveformController {
    enum Phase: Equatable {
        case idle
        /// Looking at caches, debouncing, or checking for an audio track. Nothing on screen yet.
        case pending
        /// Decoding a clip that has sound: a faint placeholder line.
        case loading
        case ready(AudioWaveform)
        case unavailable

        var showsRow: Bool {
            switch self {
            case .loading, .ready: return true
            case .idle, .pending, .unavailable: return false
            }
        }
    }

    private(set) var request: AudioWaveformRequest?
    private(set) var phase: Phase = .idle
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private let debounce: Duration

    init(debounce: Duration = AudioWaveformService.decodeDebounce) {
        self.debounce = debounce
    }

    func show(_ next: AudioWaveformRequest?) {
        guard next != request else { return }
        job?.cancel()
        job = nil
        request = next
        guard let next, next.kind != .image else {
            phase = next == nil ? .idle : .unavailable
            return
        }
        phase = .pending
        let debounce = debounce
        job = Task { [weak self] in
            if let hit = await AudioWaveformService.cached(next) {
                self?.finish(next, .ready(hit))
                return
            }
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            guard await AudioWaveformService.hasAudioTrack(url: next.url) else {
                self?.finish(next, .unavailable)
                return
            }
            guard !Task.isCancelled, let self, self.request == next else { return }
            self.phase = .loading
            let result = await AudioWaveformService.load(next)
            self.finish(next, result.map { .ready($0) } ?? .unavailable)
        }
    }

    private func finish(_ request: AudioWaveformRequest, _ phase: Phase) {
        guard !Task.isCancelled, self.request == request else { return }
        self.phase = phase
    }

    /// The warehouse at `root` is being released: stop reading its files.
    func release(root: URL) {
        guard let request, WarehouseEject.isURL(request.url, inside: root) else { return }
        show(nil)
    }

    var waveform: AudioWaveform? {
        if case .ready(let waveform) = phase { return waveform }
        return nil
    }
}

final class WaveformCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}
