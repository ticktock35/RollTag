import AVFoundation
import AppKit
import SwiftUI
import XCTest
@testable import RollTag

final class AudioWaveformTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs = []
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rolltag-waveform-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    // MARK: Bin reduction

    func testPeaksLandInTheRightBins() {
        var samples = [Float](repeating: 0, count: 1000)
        samples[105] = 0.5   // bin 1 of 10
        samples[750] = -1.0  // bin 7, negative peaks count by magnitude
        samples[999] = 0.25  // last bin
        let peaks = WaveformBinReducer.reduce(samples, binCount: 10)
        XCTAssertEqual(peaks.count, 10)
        XCTAssertEqual(peaks[7], 255)
        XCTAssertEqual(peaks[1], 128)
        XCTAssertEqual(peaks[9], 64)
        for bin in [0, 2, 3, 4, 5, 6, 8] {
            XCTAssertEqual(peaks[bin], 0, "bin \(bin)")
        }
    }

    func testNormalisesToLoudestBin() {
        let samples = (0..<400).map { index -> Float in index < 200 ? 0.5 : 0.25 }
        let peaks = WaveformBinReducer.reduce(samples, binCount: 4)
        XCTAssertEqual(peaks, [255, 255, 128, 128])
    }

    func testInterleavedChannelsUseLoudestChannel() {
        // 4 stereo frames: left quiet, right loud in the second half.
        let samples: [Float] = [0.1, 0.0, 0.1, 0.0, 0.0, 0.8, 0.0, 0.8]
        let peaks = WaveformBinReducer.reduce(samples, binCount: 2, channels: 2)
        XCTAssertEqual(peaks, [32, 255])
    }

    func testStreamingChunksMatchOneShot() {
        let samples = (0..<10_007).map { Float(sin(Double($0) * 0.013)) * Float($0 % 97) / 97 }
        let oneShot = WaveformBinReducer.reduce(samples, binCount: 333)
        var reducer = WaveformBinReducer(binCount: 333, expectedFrames: samples.count)
        var offset = 0
        while offset < samples.count {
            let end = min(offset + 517, samples.count)
            reducer.add(Array(samples[offset..<end]))
            offset = end
        }
        XCTAssertEqual(reducer.normalized(), oneShot)
        XCTAssertEqual(reducer.framesSeen, samples.count)
    }

    func testSilentAndEmptyInputGiveFlatZeros() {
        XCTAssertEqual(WaveformBinReducer.reduce([Float](repeating: 0, count: 500), binCount: 5), [0, 0, 0, 0, 0])
        XCTAssertEqual(WaveformBinReducer.reduce([Float](repeating: 0.00001, count: 500), binCount: 5), [0, 0, 0, 0, 0])
        let empty = WaveformBinReducer.reduce([], binCount: 5)
        XCTAssertEqual(empty, [0])
        XCTAssertTrue(AudioWaveform(peaks: empty, duration: 0).isSilent)
    }

    func testFewerFramesThanBinsClampsBinCount() {
        let peaks = WaveformBinReducer.reduce([0.5, 1, 0.25], binCount: 1500)
        XCTAssertEqual(peaks, [128, 255, 64])
    }

    func testFramesPastTheEstimateGoToTheLastBin() {
        var reducer = WaveformBinReducer(binCount: 4, expectedFrames: 8)
        reducer.add([0, 0, 0, 0, 0, 0, 0, 0, 0, 0.9])
        XCTAssertEqual(reducer.normalized(), [0, 0, 0, 255])
    }

    // MARK: Cache format

    func testCacheRoundTrip() {
        let waveform = AudioWaveform(peaks: [0, 12, 255, 128, 7], duration: 12.345)
        let stamp = WaveformSourceStamp(size: 3_221_225_472, modified: 1_796_450_890.25)
        let data = AudioWaveformCache.encode(waveform, stamp: stamp)
        XCTAssertEqual(data.count, AudioWaveformCache.headerSize + 5)
        let decoded = AudioWaveformCache.decode(data)
        XCTAssertEqual(decoded?.waveform, waveform)
        XCTAssertEqual(decoded?.stamp, stamp)
    }

    func testCacheRejectsCorruptData() {
        let waveform = AudioWaveform(peaks: [1, 2, 3], duration: 1)
        let data = AudioWaveformCache.encode(waveform, stamp: WaveformSourceStamp(size: 1, modified: 1))
        XCTAssertNil(AudioWaveformCache.decode(data.dropLast()))
        XCTAssertNil(AudioWaveformCache.decode(Data("nope".utf8)))
        var badMagic = data
        badMagic[0] = 0
        XCTAssertNil(AudioWaveformCache.decode(badMagic))
        var badVersion = data
        badVersion[4] = 99
        XCTAssertNil(AudioWaveformCache.decode(badVersion))
    }

    func testDiskCacheInvalidatesWhenSizeOrMtimeChange() throws {
        let root = try makeTempDir()
        let id = UUID()
        let waveform = AudioWaveform(peaks: [10, 20, 30], duration: 3)
        let stamp = WaveformSourceStamp(size: 100, modified: 1000)
        AudioWaveformCache.write(waveform, stamp: stamp, footageID: id, warehouseRoot: root)
        let file = AudioWaveformCache.fileURL(warehouseRoot: root, footageID: id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(file.deletingLastPathComponent().lastPathComponent, "waveforms")
        XCTAssertEqual(file.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent, ".rolltag")

        XCTAssertEqual(AudioWaveformCache.read(at: file, expecting: stamp), waveform)
        XCTAssertNil(AudioWaveformCache.read(at: file, expecting: WaveformSourceStamp(size: 101, modified: 1000)))
        XCTAssertNil(AudioWaveformCache.read(at: file, expecting: WaveformSourceStamp(size: 100, modified: 1001)))

        AudioWaveformCache.remove(footageID: id, warehouseRoot: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testWriteNeverRecreatesMissingWarehouseRoot() throws {
        let parent = try makeTempDir()
        let root = parent.appendingPathComponent("gone")
        AudioWaveformCache.write(
            AudioWaveform(peaks: [1], duration: 1),
            stamp: WaveformSourceStamp(size: 1, modified: 1),
            footageID: UUID(),
            warehouseRoot: root
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testWriteAndRemoveSkipEjectingWarehouse() throws {
        let root = try makeTempDir()
        let id = UUID()
        let stamp = WaveformSourceStamp(size: 1, modified: 1)
        ThumbnailWriteGate.shared.block(root: root)
        defer { ThumbnailWriteGate.shared.unblock(root: root) }
        AudioWaveformCache.write(AudioWaveform(peaks: [1], duration: 1), stamp: stamp, footageID: id, warehouseRoot: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".rolltag").path))

        ThumbnailWriteGate.shared.unblock(root: root)
        AudioWaveformCache.write(AudioWaveform(peaks: [1], duration: 1), stamp: stamp, footageID: id, warehouseRoot: root)
        let file = AudioWaveformCache.fileURL(warehouseRoot: root, footageID: id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        ThumbnailWriteGate.shared.block(root: root)
        AudioWaveformCache.remove(footageID: id, warehouseRoot: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testRemoveFootageDeletesWaveformCache() throws {
        let root = try makeTempDir()
        let id = UUID()
        let db = try WarehouseDatabase(rootURL: root, warehouseID: UUID())
        defer { db.close() }
        let stamp = WaveformSourceStamp(size: 1, modified: 1)
        AudioWaveformCache.write(AudioWaveform(peaks: [1, 2], duration: 1), stamp: stamp, footageID: id, warehouseRoot: root)
        let file = AudioWaveformCache.fileURL(warehouseRoot: root, footageID: id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        try db.removeFootage(id: id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testMemoryCacheIsLRUAndChecksStamp() {
        let cache = AudioWaveformMemoryCache(capacity: 2)
        let a = UUID(), b = UUID(), c = UUID()
        let stamp = WaveformSourceStamp(size: 1, modified: 1)
        let wave = AudioWaveform(peaks: [1], duration: 1)
        cache.insert(wave, for: a, stamp: stamp)
        cache.insert(wave, for: b, stamp: stamp)
        XCTAssertNotNil(cache.waveform(for: a, stamp: stamp)) // a is now most recent
        cache.insert(wave, for: c, stamp: stamp)               // evicts b
        XCTAssertNil(cache.waveform(for: b, stamp: stamp))
        XCTAssertNotNil(cache.waveform(for: a, stamp: stamp))
        XCTAssertNotNil(cache.waveform(for: c, stamp: stamp))
        XCTAssertNil(cache.waveform(for: a, stamp: WaveformSourceStamp(size: 2, modified: 1)))
        XCTAssertNil(cache.waveform(for: a, stamp: stamp), "stale entry is dropped")
        XCTAssertEqual(cache.count, 1)
    }

    // MARK: Decoding a real file

    /// 1 s of loud sine, then 1 s of silence.
    private func writeBurstThenSilence(in dir: URL, sampleRate: Double = 44_100, channels: AVAudioChannelCount = 2) throws -> URL {
        let url = dir.appendingPathComponent("burst.caf")
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for channel in 0..<Int(channels) {
            let data = buffer.floatChannelData![channel]
            for frame in 0..<Int(frames) {
                data[frame] = Float(0.8 * sin(2 * .pi * 440 * Double(frame) / sampleRate))
            }
        }
        try file.write(from: buffer)
        let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        silence.frameLength = frames
        for channel in 0..<Int(channels) {
            silence.floatChannelData![channel].update(repeating: 0, count: Int(frames))
        }
        try file.write(from: silence)
        return url
    }

    func testGeneratesWaveformWithLoudPartInFirstHalf() async throws {
        let dir = try makeTempDir()
        let url = try writeBurstThenSilence(in: dir)
        let waveform = try await AudioWaveformService.generate(url: url, binCount: 200)
        let result = try XCTUnwrap(waveform)
        XCTAssertEqual(result.binCount, 200)
        XCTAssertEqual(result.duration, 2, accuracy: 0.05)
        let firstHalf = result.peaks[5..<95]
        let secondHalf = result.peaks[105..<200]
        XCTAssertGreaterThan(firstHalf.min() ?? 0, 200, "loud burst fills the first half")
        XCTAssertLessThan(secondHalf.max() ?? 255, 5, "second half is silent")
        XCTAssertEqual(result.peaks.max(), 255)
    }

    func testFileWithoutAudioTrackHasNoWaveform() async throws {
        let dir = try makeTempDir()
        let url = dir.appendingPathComponent("not-media.mov")
        try Data("not a movie".utf8).write(to: url)
        let waveform = try? await AudioWaveformService.generate(url: url)
        XCTAssertNil(waveform ?? nil)
    }

    func testGenerateStopsWhenCancelled() async throws {
        let dir = try makeTempDir()
        let url = try writeBurstThenSilence(in: dir)
        do {
            _ = try await AudioWaveformService.generate(url: url, isCancelled: { true })
            XCTFail("expected cancellation")
        } catch AudioWaveformService.Failure.cancelled {
            // expected
        }
    }

    func testLoadWritesCacheAndReusesIt() async throws {
        let root = try makeTempDir()
        let url = try writeBurstThenSilence(in: root)
        let id = UUID()
        let request = AudioWaveformRequest(footageID: id, url: url, kind: .audio, warehouseRoot: root)
        let first = await AudioWaveformService.load(request)
        XCTAssertNotNil(first)
        let file = AudioWaveformCache.fileURL(warehouseRoot: root, footageID: id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        AudioWaveformMemoryCache.shared.remove(id)
        let stamp = try XCTUnwrap(WaveformSourceStamp.of(url))
        XCTAssertEqual(AudioWaveformCache.read(at: file, expecting: stamp), first)
        let second = await AudioWaveformService.load(request)
        XCTAssertEqual(second, first)
        AudioWaveformCache.remove(footageID: id, warehouseRoot: root)

        let image = AudioWaveformRequest(footageID: UUID(), url: url, kind: .image, warehouseRoot: root)
        let none = await AudioWaveformService.load(image)
        XCTAssertNil(none)
    }

    func testWaveformPreferenceDefaultsOnAndOnlyWritesWhenOff() throws {
        let home = try makeTempDir()
        let store = PreferenceStore(homeDirectory: home)
        XCTAssertTrue(PreferenceFile.empty.showsAudioWaveform)
        var file = PreferenceFile.empty
        try store.save(file)
        let saved = try String(contentsOf: store.configURL, encoding: .utf8)
        XCTAssertFalse(saved.contains("showsAudioWaveform"))
        XCTAssertTrue(try store.load().showsAudioWaveform)

        file.showsAudioWaveform = false
        try store.save(file)
        XCTAssertFalse(try store.load().showsAudioWaveform)

        try Data(#"{"version":1,"warehouses":[]}"#.utf8).write(to: store.configURL)
        XCTAssertTrue(try store.load().showsAudioWaveform)
    }

    /// Opt-in timing on a real file: `TEST_RUNNER_ROLLTAG_WAVEFORM_BENCH=/path/to/clip.mov`. Read-only; no cache write.
    func testBenchmarkLargeFileWhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["ROLLTAG_WAVEFORM_BENCH"], !path.isEmpty else {
            throw XCTSkip("set ROLLTAG_WAVEFORM_BENCH to time a real clip")
        }
        let started = Date()
        let waveform = try await AudioWaveformService.generate(url: URL(fileURLWithPath: path))
        let elapsed = Date().timeIntervalSince(started)
        print("WAVEFORM_BENCH \(path) bins=\(waveform?.binCount ?? 0) duration=\(waveform?.duration ?? 0) elapsed=\(elapsed)s")
    }

    /// The waveform is inset by the knob's half width so x lines up with SwiftUI's small slider at 0 and at the end.
    @MainActor
    func testSliderInsetsMatchSwiftUISmallSlider() throws {
        let width: CGFloat = 300
        for value in [0.0, 1.0] {
            let host = NSHostingView(rootView: Slider(value: .constant(value), in: 0...1).controlSize(.small).frame(width: width))
            host.frame = NSRect(x: 0, y: 0, width: width, height: 30)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            guard let slider = Self.findSlider(in: host), let cell = slider.cell as? NSSliderCell else {
                throw XCTSkip("SwiftUI Slider is not NSSlider-backed on this macOS")
            }
            let knobCentre = slider.convert(cell.knobRect(flipped: slider.isFlipped), to: host).midX
            let insets = SliderTrackMetrics.knobInsets(.small)
            let expected = value == 0 ? insets.leading : width - insets.trailing
            XCTAssertEqual(knobCentre, expected, accuracy: 1, "value \(value)")
        }
    }

    @MainActor
    private static func findSlider(in view: NSView) -> NSSlider? {
        if let slider = view as? NSSlider { return slider }
        for sub in view.subviews {
            if let found = findSlider(in: sub) { return found }
        }
        return nil
    }

    // MARK: Fix round

    func testDebouncePolicyOnlyDelaysUncachedDecodes() {
        XCTAssertEqual(AudioWaveformService.decodeDelay(isCached: true), .zero)
        XCTAssertEqual(AudioWaveformService.decodeDelay(isCached: false), .milliseconds(300))
    }

    func testOnlyLoadingAndReadyInsertTheRow() {
        typealias Phase = AudioWaveformController.Phase
        XCTAssertFalse(Phase.idle.showsRow)
        XCTAssertFalse(Phase.pending.showsRow)
        XCTAssertFalse(Phase.unavailable.showsRow)
        XCTAssertTrue(Phase.loading.showsRow)
        XCTAssertTrue(Phase.ready(AudioWaveform(peaks: [1], duration: 1)).showsRow)
    }

    func testScrubTrackerEndsExactlyOnce() {
        var tracker = WaveformScrubTracker()
        XCTAssertFalse(tracker.stop(), "disappearing without a drag does not end a scrub")
        XCTAssertTrue(tracker.moved(), "first move begins")
        XCTAssertFalse(tracker.moved(), "later moves do not begin again")
        XCTAssertTrue(tracker.stop(), "disappear mid-drag ends the scrub")
        XCTAssertFalse(tracker.stop(), "the gesture's own end afterwards is a no-op")
        XCTAssertTrue(tracker.moved())
    }

    func testScrubNeedsHandlerAndKnownDuration() {
        XCTAssertTrue(WaveformScrubTracker.acceptsScrub(hasHandler: true, isEnabled: true))
        XCTAssertFalse(WaveformScrubTracker.acceptsScrub(hasHandler: true, isEnabled: false))
        XCTAssertFalse(WaveformScrubTracker.acceptsScrub(hasHandler: false, isEnabled: true))
    }

    func testTrackStartOffsetShiftsBinsToMediaTime() {
        // 10 s of media, 10 bins; the track starts at 4 s and is loud for its first second.
        var reducer = WaveformBinReducer(binCount: 10, expectedFrames: 100, startFrame: 40)
        reducer.add([Float](repeating: 0.9, count: 10) + [Float](repeating: 0, count: 50))
        let peaks = reducer.normalized()
        XCTAssertEqual(peaks[4], 255)
        for bin in [0, 1, 2, 3, 5, 6, 7, 8, 9] {
            XCTAssertEqual(peaks[bin], 0, "bin \(bin)")
        }
    }

    func testFrameCountGuardsBadInput() {
        XCTAssertEqual(AudioWaveformService.frameCount(seconds: 2, rate: 8000), 16_000)
        XCTAssertEqual(AudioWaveformService.frameCount(seconds: .nan, rate: 8000), 0)
        XCTAssertEqual(AudioWaveformService.frameCount(seconds: .infinity, rate: 8000), 0)
        XCTAssertEqual(AudioWaveformService.frameCount(seconds: -3, rate: 8000), 0)
        XCTAssertEqual(AudioWaveformService.frameCount(seconds: 1e300, rate: 8000), 2_000_000_000_000)
        let reducer = WaveformBinReducer(binCount: 1500, expectedFrames: AudioWaveformService.frameCount(seconds: .nan, rate: 1))
        XCTAssertEqual(reducer.binCount, 1)
    }

    func testReadSkipsOversizedFileWithoutDecoding() throws {
        let root = try makeTempDir()
        let id = UUID()
        let stamp = WaveformSourceStamp(size: 5, modified: 5)
        let file = AudioWaveformCache.fileURL(warehouseRoot: root, footageID: id)
        AudioWaveformCache.write(AudioWaveform(peaks: [9, 8], duration: 1), stamp: stamp, footageID: id, warehouseRoot: root)
        XCTAssertNotNil(AudioWaveformCache.read(at: file, expecting: stamp))
        var big = AudioWaveformCache.encode(AudioWaveform(peaks: [9, 8], duration: 1), stamp: stamp)
        big.append(Data(count: AudioWaveformCache.maxBins + 1))
        try big.write(to: file)
        XCTAssertNil(AudioWaveformCache.read(at: file, expecting: stamp))
        try Data([1, 2, 3]).write(to: file)
        XCTAssertNil(AudioWaveformCache.read(at: file, expecting: stamp))
    }

    func testOrphanSweepFollowsThumbnailRulesAndGate() throws {
        let root = try makeTempDir()
        let keep = UUID(), orphan = UUID()
        let stamp = WaveformSourceStamp(size: 1, modified: 1)
        for id in [keep, orphan] {
            AudioWaveformCache.write(AudioWaveform(peaks: [1], duration: 1), stamp: stamp, footageID: id, warehouseRoot: root)
        }
        let folder = AudioWaveformCache.directory(warehouseRoot: root)
        let junk = folder.appendingPathComponent("not-a-uuid.bin")
        let other = folder.appendingPathComponent("notes.txt")
        try Data([1]).write(to: junk)
        try Data([1]).write(to: other)

        ThumbnailWriteGate.shared.block(root: root)
        AudioWaveformCache.sweepOrphans(warehouseRoot: root, keep: [keep])
        XCTAssertTrue(FileManager.default.fileExists(atPath: AudioWaveformCache.fileURL(warehouseRoot: root, footageID: orphan).path))
        ThumbnailWriteGate.shared.unblock(root: root)

        AudioWaveformCache.sweepOrphans(warehouseRoot: root, keep: [keep])
        XCTAssertTrue(FileManager.default.fileExists(atPath: AudioWaveformCache.fileURL(warehouseRoot: root, footageID: keep).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: AudioWaveformCache.fileURL(warehouseRoot: root, footageID: orphan).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: junk.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))

        // No waveforms folder: nothing happens, nothing is created.
        let empty = try makeTempDir()
        AudioWaveformCache.sweepOrphans(warehouseRoot: empty, keep: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: empty.appendingPathComponent(".rolltag").path))
    }

    func testApplySweepsOrphanWaveforms() throws {
        let root = try makeTempDir()
        let db = try WarehouseDatabase(rootURL: root, warehouseID: UUID())
        defer { db.close() }
        let orphan = UUID()
        AudioWaveformCache.write(
            AudioWaveform(peaks: [1], duration: 1),
            stamp: WaveformSourceStamp(size: 1, modified: 1),
            footageID: orphan,
            warehouseRoot: root
        )
        try db.apply(outcome: ReconcileOutcome(records: [], hashedPaths: [], duplicateHashes: []))
        XCTAssertFalse(FileManager.default.fileExists(atPath: AudioWaveformCache.fileURL(warehouseRoot: root, footageID: orphan).path))
    }

    func testInflightSharesOneDecodeAndSurvivesOneCallerLeaving() async throws {
        let inflight = AudioWaveformInflight()
        let key = AudioWaveformInflight.Key(footageID: UUID(), stamp: WaveformSourceStamp(size: 1, modified: 1))
        let gate = AsyncGate()
        let expected = AudioWaveform(peaks: [7], duration: 1)
        let start: @Sendable (WaveformCancelFlag) async -> AudioWaveform? = { flag in
            await gate.wait()
            return flag.isSet ? nil : expected
        }
        let (tokenA, taskA) = await inflight.acquire(key, start: start)
        let (tokenB, taskB) = await inflight.acquire(key, start: start)
        let started = await inflight.startedCount
        XCTAssertEqual(started, 1, "second caller joins the running decode")

        await inflight.release(key, token: tokenA)  // caller A gave up
        await gate.open()
        let valueB = await taskB.value
        XCTAssertEqual(valueB, expected, "B still gets the decode A abandoned")
        let valueA = await taskA.value
        XCTAssertEqual(valueA, expected)
        await inflight.release(key, token: tokenB)
        await inflight.release(key, token: tokenB) // double release is harmless
    }

    func testInflightCancelsWhenLastCallerLeaves() async throws {
        let inflight = AudioWaveformInflight()
        let key = AudioWaveformInflight.Key(footageID: UUID(), stamp: WaveformSourceStamp(size: 1, modified: 1))
        let gate = AsyncGate()
        let (token, task) = await inflight.acquire(key) { flag in
            await gate.wait()
            return flag.isSet ? nil : AudioWaveform(peaks: [1], duration: 1)
        }
        await inflight.release(key, token: token)
        let running = await inflight.runningCount
        XCTAssertEqual(running, 0)
        await gate.open()
        let value = await task.value
        XCTAssertNil(value, "the decode saw the cancel flag")
    }

    func testTwoConcurrentLoadsDecodeOnce() async throws {
        let root = try makeTempDir()
        let url = try writeBurstThenSilence(in: root)
        let request = AudioWaveformRequest(footageID: UUID(), url: url, kind: .audio, warehouseRoot: root)
        let inflight = AudioWaveformInflight()
        async let first = AudioWaveformService.load(request, inflight: inflight)
        async let second = AudioWaveformService.load(request, inflight: inflight)
        let (a, b) = await (first, second)
        XCTAssertNotNil(a)
        XCTAssertEqual(a, b)
        let started = await inflight.startedCount
        XCTAssertEqual(started, 1)
        AudioWaveformCache.remove(footageID: request.footageID, warehouseRoot: root)
    }

    @MainActor
    func testControllerShowsCachedWaveformWithoutDebounce() async throws {
        let root = try makeTempDir()
        let url = try writeBurstThenSilence(in: root)
        let request = AudioWaveformRequest(footageID: UUID(), url: url, kind: .audio, warehouseRoot: root)
        let stamp = try XCTUnwrap(WaveformSourceStamp.of(url))
        let cached = AudioWaveform(peaks: [3, 2, 1], duration: 2)
        AudioWaveformMemoryCache.shared.insert(cached, for: request.footageID, stamp: stamp)
        defer { AudioWaveformMemoryCache.shared.remove(request.footageID) }

        let controller = AudioWaveformController(debounce: .seconds(30))
        controller.show(request)
        XCTAssertEqual(controller.phase, .pending)
        let deadline = Date().addingTimeInterval(2)
        while controller.phase != .ready(cached), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(controller.phase, .ready(cached), "a cached waveform skips the 30 s debounce")
    }

    @MainActor
    func testControllerNeverInsertsRowForFileWithoutAudio() async throws {
        let root = try makeTempDir()
        let url = root.appendingPathComponent("silent-movie.mov")
        try Data("no tracks here".utf8).write(to: url)
        let request = AudioWaveformRequest(footageID: UUID(), url: url, kind: .video, warehouseRoot: root)
        let controller = AudioWaveformController(debounce: .zero)
        var sawRow = false
        controller.show(request)
        let deadline = Date().addingTimeInterval(2)
        while controller.phase != .unavailable, Date() < deadline {
            sawRow = sawRow || controller.phase.showsRow
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(controller.phase, .unavailable)
        XCTAssertFalse(sawRow)
        XCTAssertFalse(FileManager.default.fileExists(atPath: AudioWaveformCache.directory(warehouseRoot: root).path))
    }

    @MainActor
    func testTurningSettingOffDropsTheTrimAndPlayerRequest() throws {
        let temp = try makeTempDir()
        let warehouseURL = temp.appendingPathComponent("W")
        try FileManager.default.createDirectory(at: warehouseURL, withIntermediateDirectories: true)
        let warehouseID = UUID()
        let db = try WarehouseDatabase(rootURL: warehouseURL, warehouseID: warehouseID)
        let clip = FootageSnapshot(
            id: UUID(), relativePath: "clip.mov", filename: "clip.mov", size: 3, mtime: 1, contentHash: "h",
            phash: nil, status: .available, tags: [], userNotes: "", parentID: nil, duration: 2,
            width: 10, height: 10, capturedAt: nil, needsReanalysis: false, capturedAtHasTimeZone: true,
            latitude: nil, longitude: nil, gpsSource: nil
        )
        try db.insert(clip)
        db.close()
        try Data([1, 2, 3]).write(to: warehouseURL.appendingPathComponent("clip.mov"))

        let model = AppModel(store: PreferenceStore(homeDirectory: temp.appendingPathComponent("home")), catalog: TagCatalog(categories: []))
        var preference = PreferenceFile.empty
        preference.warehouses = [WarehousePreference(id: warehouseID, name: "W", path: warehouseURL.path, bookmark: nil)]
        model.preference = preference
        model.refreshOnlineState()
        model.reloadFootage()
        let footage = try XCTUnwrap(model.footage(id: clip.id))
        let url = warehouseURL.appendingPathComponent("clip.mov")

        XCTAssertNotNil(model.waveformRequest(footage: footage, url: url))
        model.updateShowsAudioWaveform(false)
        XCTAssertNil(model.waveformRequest(footage: footage, url: url), "trim strip and scrub bars drop it at once")
        model.updateShowsAudioWaveform(true)
        XCTAssertNotNil(model.waveformRequest(footage: footage, url: url))
    }
}

/// Lets a test hold a fake decode until it says go.
private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
