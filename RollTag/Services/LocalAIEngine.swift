import CoreGraphics
import Foundation
import ImageIO
import Vision

/// Apple Vision: reports what the system's detectors found in the frames, and nothing worked out from it.
final class LocalAIEngine: Sendable {
    static let shared = LocalAIEngine()

    private init() {}

    func suggest(scheme: LocalAIScheme, frames: [Data], catalog: TagCatalog) async throws -> [String: Any] {
        guard scheme == .appleVision else { throw AITagError.unsupportedProvider }
        let images = pickSampleFrames(frames).compactMap { cgImage(from: $0) }
        guard !images.isEmpty else { throw AITagError.missingFrames }
        return suggestions(from: detect(in: images), catalog: catalog)
    }

    private struct Findings {
        var people = 0
        var hasHands = false
        var animals: [String] = []
        /// Highest confidence of each label the classifier is sure of.
        var labels: [String: Float] = [:]
        var text: [String] = []
    }

    private func detect(in images: [CGImage]) -> Findings {
        var findings = Findings()
        for image in images {
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            let classify = VNClassifyImageRequest()
            let animals = VNRecognizeAnimalsRequest()
            let faces = VNDetectFaceRectanglesRequest()
            let bodies = VNDetectHumanRectanglesRequest()
            let hands = VNDetectHumanHandPoseRequest()
            hands.maximumHandCount = 2
            let text = VNRecognizeTextRequest()
            text.recognitionLevel = .fast
            text.usesLanguageCorrection = false
            text.minimumTextHeight = 0.04
            try? handler.perform([classify, animals, faces, bodies, hands, text])

            var frameAnimals: [String] = []
            for animal in animals.results ?? [] {
                if let label = animal.labels.first, label.confidence >= 0.5 {
                    frameAnimals.append(label.identifier.lowercased())
                }
            }
            for animal in frameAnimals where !findings.animals.contains(animal) { findings.animals.append(animal) }

            // The body detector also takes an animal for a person; then only a face makes it one.
            let bodyCount = (bodies.results ?? []).filter { $0.confidence >= 0.5 }.count
            let isAnimal = !frameAnimals.isEmpty && (faces.results ?? []).isEmpty && bodyCount <= 1
            findings.people = max(findings.people, isAnimal ? 0 : bodyCount)

            if (hands.results ?? []).contains(where: { $0.confidence >= 0.35 }) { findings.hasHands = true }

            for label in classify.results ?? [] where label.hasMinimumPrecision(0.9, forRecall: 0.01) {
                let id = label.identifier.lowercased()
                findings.labels[id] = max(findings.labels[id] ?? 0, label.confidence)
            }

            for line in text.results ?? [] {
                guard let candidate = line.topCandidates(1).first, candidate.confidence >= 0.65 else { continue }
                let cleaned = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                if (2...30).contains(cleaned.count) { findings.text.append(cleaned) }
            }
        }
        return findings
    }

    private func suggestions(from findings: Findings, catalog: TagCatalog) -> [String: Any] {
        var tags: [[String: String]] = []
        var seenTags = Set<String>()
        var keywords: [String] = []
        var seenKeywords = Set<String>()

        func addTag(_ category: String, _ value: String) {
            guard catalog.categories.contains(where: { $0.id == category && $0.tags.contains { $0.id == value } }),
                  seenTags.insert("\(category)/\(value)").inserted
            else { return }
            tags.append(["category": category, "value": value])
        }
        func addKeyword(_ raw: String) {
            guard let formatted = StockKeywordExpander.gettyKeyword(raw), seenKeywords.insert(formatted).inserted else {
                return
            }
            keywords.append(formatted)
        }

        switch findings.people {
        case ...0:
            addTag("people", "none")
            addKeyword("no people")
        case 1:
            addTag("people", "one")
            addKeyword("one person")
        case 2:
            addTag("people", "two")
            addKeyword("two people")
        case 3...10:
            addTag("people", "group")
            addKeyword("group of people")
        default:
            addTag("people", "crowd")
            addKeyword("crowd of people")
        }
        if findings.people > 0, findings.hasHands { addTag("people", "hands") }

        // The recognizer knows cats and dogs.
        for animal in findings.animals {
            addTag("animals", "pet")
            addKeyword(animal)
        }

        let labels = findings.labels.filter { !skippedLabels.contains($0.key) }.sorted {
            $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key
        }
        for (id, _) in labels {
            let label = id.replacingOccurrences(of: "_", with: " ")
            addKeyword(label)
            if tags.count < 12, let match = StockKeywordExpander.firstCatalogMatch(label, catalog: catalog) {
                addTag(match.categoryID, match.tagID)
            }
        }
        findings.text.forEach(addKeyword)

        return [
            "tags": tags,
            "keywords": Array(keywords.prefix(22)),
            "provider": AIProvider.appleVision.rawValue,
            "model": LocalAIScheme.appleVision.rawValue,
        ]
    }

    private func pickSampleFrames(_ frames: [Data], maxCount: Int = 4) -> [Data] {
        guard frames.count > maxCount else { return frames }
        let step = Double(frames.count - 1) / Double(maxCount - 1)
        return (0..<maxCount).map { frames[min(Int((Double($0) * step).rounded()), frames.count - 1)] }
    }

    private func cgImage(from data: Data, maxEdge: Int = 768) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Labels that say nothing about the picture, or guess someone's age.
    private let skippedLabels: Set<String> = [
        "photograph", "photography", "image", "art", "screenshot", "material", "textile", "structure", "container",
        "surface", "object", "matter", "optical_equipment", "people", "child", "baby", "infant", "toddler", "adult",
        "senior", "elderly", "teen", "teenager",
    ]
}
