import CoreGraphics
import Foundation

/// What the model said about one photo or video, cleaned up.
struct ClipDescription: Equatable, Sendable {
    enum Setting: String, Sendable {
        case indoor, outdoor, unclear
    }

    struct Tag: Equatable, Sendable {
        var zh: String
        /// Only from answers to the first prompt, which asked for tags in both languages. Nil when the two lists did not
        /// have the same length: then nothing says which belongs to which.
        var en: String?
    }

    var captionZH: String
    /// Empty if the model left it out.
    var captionEN: String
    var setting: Setting
    var tags: [Tag]

    /// Reads the first complete JSON object in the answer. Nil when there is none, or a field is missing or has the
    /// wrong type. The same if there are no tags, or most of them are not in Chinese; one brand name among them is fine.
    init?(answer: String) {
        guard let json = Self.firstObject(in: answer),
              let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let captionZH = object["caption_zh"] as? String, let captionEN = (object["caption_en"] ?? "") as? String,
              let setting = (object["setting"] as? String).flatMap({
                  Setting(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
              }),
              let zh = object["tags_zh"] as? [String], let en = (object["tags_en"] ?? [String]()) as? [String]
        else { return nil }
        let words = zh.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let foreign = words.filter { $0.range(of: "\\p{Han}", options: .regularExpression) == nil }
        guard !words.isEmpty, foreign.count * 2 <= words.count else { return nil }
        // Together: a short tag alone often does not show which script it is in.
        let texts = TaiwanChinese.converted([captionZH.trimmingCharacters(in: .whitespacesAndNewlines)] + zh)
        self.captionZH = ClipCaptionCleaner.cleaned(texts[0])
        self.captionEN = captionEN.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !self.captionZH.isEmpty else { return nil }
        self.setting = setting
        let paired = zh.count == en.count
        tags = ClipTagCleaner.cleaned(texts.dropFirst().enumerated().map { Tag(zh: $1, en: paired ? en[$0] : nil) })
    }

    /// The tags to write. A tag the built-in catalog has under the same Chinese name becomes that one; any other also
    /// gets its English word if there is one. Indoor and outdoor only ever come from `setting`.
    func assignments(catalog: TagCatalog) -> [TagAssignment] {
        var result: [TagAssignment] = []
        switch setting {
        case .indoor: result.append(.ai(category: "place", value: "indoor"))
        case .outdoor: result.append(.ai(category: "place", value: "outdoor"))
        case .unclear: break
        }
        for tag in tags {
            if let match = Self.catalogTag(named: tag.zh, in: catalog) {
                result.append(match)
                continue
            }
            result.append(.ai(category: TagAssignment.customCategory, value: tag.zh))
            if let en = (tag.en ?? Self.english(for: tag.zh)).flatMap(StockKeywordExpander.gettyKeyword),
               en != StockKeywordExpander.stockKeyword(tag.zh) {
                result.append(.ai(category: TagAssignment.customCategory, value: en))
            }
        }
        return TagAssignment.uniqued(result)
    }

    /// Only for the whole tag: put together from its parts, or spelled the way it sounds, it would be a guess.
    static func english(for zh: String) -> String? {
        ClipTagCleaner.english(for: zh) ?? EnglishKeywordDictionary.exactEnglishName(for: zh)
    }

    private static func catalogTag(named name: String, in catalog: TagCatalog) -> TagAssignment? {
        for category in catalog.categories {
            if let tag = category.tags.first(where: { $0.names["zh-Hant"] == name }) {
                return .ai(category: category.id, value: tag.id)
            }
        }
        return nil
    }

    /// From the first `{` whose braces close again, not counting those inside strings.
    static func firstObject(in text: String) -> String? {
        var start = text.startIndex
        while let open = text[start...].firstIndex(of: "{") {
            var depth = 0
            var inString = false
            var escaped = false
            for index in text[open...].indices {
                let character = text[index]
                if escaped {
                    escaped = false
                } else if inString {
                    if character == "\\" { escaped = true } else if character == "\"" { inString = false }
                } else if character == "\"" {
                    inString = true
                } else if character == "{" {
                    depth += 1
                } else if character == "}" {
                    depth -= 1
                    if depth == 0 { return String(text[open...index]) }
                }
            }
            start = text.index(after: open)
        }
        return nil
    }
}

enum ClipDescriber {
    /// Answers a prompt about some pictures: the engine, or a stand-in in tests.
    typealias Answer = @Sendable (_ prompt: String, _ images: [CGImage], _ model: URL) async throws -> String

    enum Failure: LocalizedError {
        /// Twice no usable answer. Nothing is guessed in its place.
        case unusableAnswer

        var errorDescription: String? { String(localized: "clip.error.unusableAnswer") }
    }

    static func describe(_ images: [CGImage], model: URL, answer: Answer) async throws -> ClipDescription {
        let prompt = ClipPrompt.text(frameCount: images.count)
        if let result = ClipDescription(answer: try await answer(prompt, images, model)) { return result }
        try Task.checkCancellation()
        // At temperature 0 the same question gets the same answer, so the second one says what was wrong.
        let again = prompt + "\n" + ClipPrompt.retryNote
        guard let result = ClipDescription(answer: try await answer(again, images, model)) else {
            throw Failure.unusableAnswer
        }
        return result
    }
}
