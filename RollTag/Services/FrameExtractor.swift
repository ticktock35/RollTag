import AppKit
import AVFoundation
import Foundation

enum FrameExtractor {
    static let defaultCount = 6
    static let maxEdge: CGFloat = 768
    /// For the local model. Reading a picture takes most of its time, and at 768 px it described the same things.
    static let clipMaxEdge: CGFloat = 512

    static func sampleFractions(count: Int = defaultCount) -> [Double] {
        guard count > 1 else { return [0.5] }
        return (0..<count).map { index in
            let t = Double(index) / Double(count - 1)
            return 0.05 + t * 0.90
        }
    }

    /// What the local model looks at: three moments of a video, or the photo itself, longest edge 512 px.
    static let clipFractions = [0.15, 0.5, 0.85]

    static func clipImages(url: URL, maxEdge: CGFloat = clipMaxEdge) async -> [CGImage] {
        // The nearest key frame can be seconds away, and one and the same for all three in a short clip.
        await jpegStills(url: url, fractions: clipFractions, tolerance: 0.05, maxEdge: maxEdge).compactMap { data in
            CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        }
    }

    /// `tolerance` is how far off a frame may be, as a part of the duration. Nil takes the nearest key frame.
    static func jpegStills(
        url: URL, fractions: [Double] = sampleFractions(), tolerance: Double? = nil, maxEdge: CGFloat = maxEdge
    ) async -> [Data] {
        if MediaKind.of(filename: url.lastPathComponent) == .image {
            return stillImageJPEG(url: url, maxEdge: maxEdge).map { [$0] } ?? []
        }
        if MediaKind.of(filename: url.lastPathComponent) == .audio {
            return []
        }

        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration = (try? await asset.load(.duration))?.seconds ?? 0
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxEdge, height: maxEdge)
        let slack = tolerance.map { CMTime(seconds: max(0, duration.isFinite ? duration : 0) * $0, preferredTimescale: 600) }
            ?? .positiveInfinity
        generator.requestedTimeToleranceBefore = slack
        generator.requestedTimeToleranceAfter = slack

        let times: [Double]
        if duration.isFinite, duration > 0.05 {
            times = fractions.map { fraction in
                min(max(duration * fraction, 0), max(duration - 0.04, 0))
            }
        } else {
            times = [0, 0.1, 1]
        }

        var frames: [Data] = []
        var seen = Set<Data>()
        for seconds in times {
            if Task.isCancelled { return frames }
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            guard let cg = try? generator.copyCGImage(at: time, actualTime: nil),
                  let data = ThumbnailService.jpegData(from: cg, maxEdge: maxEdge, quality: 0.7),
                  seen.insert(data).inserted
            else { continue }
            frames.append(data)
        }

        if frames.isEmpty, let fallback = stillImageJPEG(url: url, maxEdge: maxEdge) {
            frames = [fallback]
        }
        return frames
    }

    private static func stillImageJPEG(url: URL, maxEdge: CGFloat) -> Data? {
        guard let image = ThumbnailService.stillImage(url: url, maxEdge: maxEdge, preferEmbedded: false),
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return nil }
        return ThumbnailService.jpegData(from: cg, maxEdge: maxEdge, quality: 0.7)
    }
}
