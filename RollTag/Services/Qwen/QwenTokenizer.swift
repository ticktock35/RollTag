import Foundation
import MLXLMCommon

/// Reads the model folder's `tokenizer.json`: byte-level BPE as Qwen uses it. mlx-swift-lm leaves the tokenizer to
/// the app; RollTag only ever sends one kind of chat message, so this is all it needs.
final class QwenTokenizer: Tokenizer, @unchecked Sendable {
    enum LoadError: Error {
        case unsupportedFile
        case unsupportedMessage
    }

    private struct Pair: Hashable {
        var left: Int
        var right: Int
    }

    private struct Merge {
        var rank: Int
        var id: Int
    }

    private struct AddedToken {
        var id: Int
        var content: String
        var isSpecial: Bool
    }

    private let vocabulary: [String: Int]
    private let merges: [Pair: Merge]
    private let bytes: [Int: [UInt8]]
    private let added: [Int: AddedToken]
    private let addedByContent: [String: Int]
    private let addedPattern: NSRegularExpression
    private let wordPattern: NSRegularExpression
    private let byteIDs: [Int]

    let bosToken: String? = nil
    let eosToken: String? = "<|im_end|>"
    let unknownToken: String? = nil

    init(tokenizerJSON data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any], model["type"] as? String == "BPE",
              let vocabulary = model["vocab"] as? [String: Int],
              let mergeList = model["merges"] as? [[String]],
              let addedList = root["added_tokens"] as? [[String: Any]],
              let split = ((root["pre_tokenizer"] as? [String: Any])?["pretokenizers"] as? [[String: Any]])?.first,
              let pattern = (split["pattern"] as? [String: String])?["Regex"]
        else { throw LoadError.unsupportedFile }

        self.vocabulary = vocabulary
        wordPattern = try NSRegularExpression(pattern: pattern)

        var merges: [Pair: Merge] = [:]
        merges.reserveCapacity(mergeList.count)
        for (rank, parts) in mergeList.enumerated() {
            guard parts.count == 2, let left = vocabulary[parts[0]], let right = vocabulary[parts[1]],
                  let id = vocabulary[parts[0] + parts[1]]
            else { throw LoadError.unsupportedFile }
            merges[Pair(left: left, right: right)] = Merge(rank: rank, id: id)
        }
        self.merges = merges

        let scalars = Self.byteScalars()
        let byteOfScalar = Dictionary(uniqueKeysWithValues: scalars.enumerated().map { ($1, UInt8($0)) })
        bytes = Dictionary(uniqueKeysWithValues: vocabulary.map { token, id in
            (id, token.unicodeScalars.compactMap { byteOfScalar[$0] })
        })
        byteIDs = try scalars.map { scalar in
            guard let id = vocabulary[String(Character(scalar))] else { throw LoadError.unsupportedFile }
            return id
        }

        var added: [Int: AddedToken] = [:]
        for item in addedList {
            guard let id = item["id"] as? Int, let content = item["content"] as? String else { continue }
            added[id] = AddedToken(id: id, content: content, isSpecial: item["special"] as? Bool ?? false)
        }
        guard !added.isEmpty else { throw LoadError.unsupportedFile }
        self.added = added
        addedByContent = Dictionary(added.values.map { ($0.content, $0.id) }, uniquingKeysWith: { first, _ in first })
        addedPattern = try NSRegularExpression(
            pattern: added.values.map { NSRegularExpression.escapedPattern(for: $0.content) }.joined(separator: "|")
        )
    }

    /// GPT-2's table: every byte gets a printable character, in byte order.
    private static func byteScalars() -> [Unicode.Scalar] {
        let printable = Set((33...126).map { $0 } + (161...172).map { $0 } + (174...255).map { $0 })
        var next = 256
        return (0...255).map { byte in
            if printable.contains(byte) { return Unicode.Scalar(UInt32(byte))! }
            defer { next += 1 }
            return Unicode.Scalar(UInt32(next))!
        }
    }

    // MARK: - Encoding

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        var ids: [Int] = []
        let whole = text as NSString
        var position = 0
        for match in addedPattern.matches(in: text, range: NSRange(location: 0, length: whole.length)) {
            let plain = NSRange(location: position, length: match.range.location - position)
            ids += encodePlain(whole.substring(with: plain))
            if let id = addedByContent[whole.substring(with: match.range)] { ids.append(id) }
            position = match.range.location + match.range.length
        }
        ids += encodePlain(whole.substring(from: position))
        return ids
    }

    private func encodePlain(_ text: String) -> [Int] {
        guard !text.isEmpty else { return [] }
        let normalized = text.precomposedStringWithCanonicalMapping
        let whole = normalized as NSString
        return wordPattern.matches(in: normalized, range: NSRange(location: 0, length: whole.length)).flatMap {
            merged(whole.substring(with: $0.range).utf8.map { byteIDs[Int($0)] })
        }
    }

    private func merged(_ start: [Int]) -> [Int] {
        var ids = start
        while ids.count > 1 {
            var best: Merge?
            for index in 0..<(ids.count - 1) {
                if let merge = merges[Pair(left: ids[index], right: ids[index + 1])], merge.rank < best?.rank ?? .max {
                    best = merge
                }
            }
            guard let best else { break }
            var next: [Int] = []
            var index = 0
            while index < ids.count {
                if index + 1 < ids.count,
                   merges[Pair(left: ids[index], right: ids[index + 1])]?.rank == best.rank {
                    next.append(best.id)
                    index += 2
                } else {
                    next.append(ids[index])
                    index += 1
                }
            }
            ids = next
        }
        return ids
    }

    // MARK: - Decoding

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        var output: [UInt8] = []
        for id in tokenIds {
            if let token = added[id] {
                if !(skipSpecialTokens && token.isSpecial) { output += Array(token.content.utf8) }
            } else if let piece = bytes[id] {
                output += piece
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    func convertTokenToId(_ token: String) -> Int? {
        addedByContent[token] ?? vocabulary[token]
    }

    func convertIdToToken(_ id: Int) -> String? {
        added[id]?.content ?? bytes[id].map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: - Chat

    /// What `chat_template.jinja` writes for user messages with images and text and a generation prompt. Anything
    /// else in that template (tools, systems, video) RollTag does not send.
    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        guard tools == nil else { throw LoadError.unsupportedMessage }
        var text = ""
        for message in messages {
            guard message["role"] as? String == "user" else { throw LoadError.unsupportedMessage }
            text += "<|im_start|>user\n"
            if let content = message["content"] as? String {
                text += content
            } else if let parts = message["content"] as? [[String: any Sendable]] {
                for part in parts {
                    if part["type"] as? String == "image" {
                        text += "<|vision_start|><|image_pad|><|vision_end|>"
                    } else if let content = part["text"] as? String {
                        text += content
                    } else {
                        throw LoadError.unsupportedMessage
                    }
                }
            } else {
                throw LoadError.unsupportedMessage
            }
            text += "<|im_end|>\n"
        }
        return encode(text: text + "<|im_start|>assistant\n", addSpecialTokens: false)
    }
}

struct QwenTokenizerLoader: TokenizerLoader {
    func load(from directory: URL) async throws -> any Tokenizer {
        try QwenTokenizer(tokenizerJSON: Data(contentsOf: directory.appendingPathComponent("tokenizer.json")))
    }
}
