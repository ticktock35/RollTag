import Foundation

/// What the local model is asked. Raise `version` whenever the wording or the picture size changes: speeds are kept per
/// version.
enum ClipPrompt {
    static let version = 2
    /// Clips described with this version or a later one count as done. Raise it only when the earlier results should all
    /// be made again. Version 1 also asked for tags in English, at 768 px.
    static let oldestCurrentVersion = 1

    static func text(frameCount: Int) -> String {
        let opening = frameCount > 1
            ? "These \(frameCount) images are frames from one video clip, in time order. Describe the clip as a whole."
            : "Describe this photo."
        return opening + "\n" + rules
    }

    /// Added when the first answer could not be used.
    static let retryNote = "Your last answer could not be used. Answer again with one complete JSON object. \"tags_zh\" must be 5 or 6 different tags written in Chinese characters (中文), not in English."

    /// One line, because line breaks and indents are tokens too. The English sentence comes first because the model sees
    /// better in English: without it, more of the Chinese tags were wrong. Asked for up to 8 tags, it fills up with guesses.
    static let rules = """
    Reply with one valid JSON object on a single line and nothing else, with exactly these keys:
    "caption_en": string, one English sentence, main subject first
    "caption_zh": string, the same sentence in Traditional Chinese as used in Taiwan (台灣正體中文, never Simplified)
    "setting": "indoor", "outdoor" or "unclear"
    "tags_zh": array of 5 or 6 separate strings in Traditional Chinese (台灣正體中文), each one specific thing, action or scene
    Rules: only what is clearly visible. Say "person" or "people", never guess gender, age, names or place names. If you cannot tell what a food, drink or object is, use a general word. Leave out anything uncertain.
    """
}
