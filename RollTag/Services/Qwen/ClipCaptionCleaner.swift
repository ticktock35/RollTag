import Foundation

/// Applies the tag rules about people and kinds of animals and food to the sentence, but only where nothing can go
/// wrong: a gender word left in is better than a broken sentence. 一位年輕女士坐在湖邊 → 一個人坐在湖邊. With a second person or
/// animal in it, or anything unexpected around the word, the sentence stays as the model wrote it.
enum ClipCaptionCleaner {
    static func cleaned(_ caption: String) -> String {
        var text = caption
        while let next = replacing(strayQuotes, with: "$1", in: text, before: signs) { text = next }
        // What a sign says is not about who is in the picture.
        let end = signs + "|[「『“《]"
        if count(anyPerson, in: text) == 1 { text = replacing(person, with: "$1個人", in: text, before: end) ?? text }
        if count(anyKind, in: text) == 1 {
            for (kind, general) in kinds { text = replacing(kind, with: "$1" + general, in: text, before: end) ?? text }
        }
        return text
    }

    private static let signs = "寫|標[示著有題語]|招牌|看板|海報|[印刻][著有]|名[為是叫]|題為"
    /// The prompt says "person", and the model puts 人 in brackets. 「人」字形屋頂 is a shape.
    private static let strayQuotes = "「(人們?|一個人|一群人)」(?![字形型])"

    private static let number = "(?<![第0-9一二兩三四五六七八九十百千幾數])[0-9一二兩三四五六七八九十百千幾數]+"
    private static let peopleWords = anyOf(ClipTagCleaner.peopleZH.union(ClipTagCleaner.peopleWordsZH).filter { $0.count > 1 })
    private static let anyPerson = "\(peopleWords)|[男女孩她]|(?<!其)他|人(?!行道|工|造)"
    /// What follows has to show that the word ends there, unlike in 女子排球選手, 女性朋友, 男孩子 or 女子騎士.
    private static let person = "(\(number))[位名個](?:(?:年輕|年幼|年長|年老|成年|中年|老年|高齡)的?|[小老])?\(peopleWords)"
        + "(?![^，。、]{0,10}(?:選手|運動員|隊|賽|組))"
        + "(?=$|[，。、；,.]|[在正站坐走蹲躺靠穿戴拿抱舉握從向朝的和與及]|手[持拿握捧中裡上]|身[穿著旁後邊上]|騎[著在車馬]|微笑|面[對向帶]|背[對著])"

    private static let anyKind = anyOf(ClipTagCleaner.generals.flatMap { $0.kindsZH.union([$0.zh]) })
    private static let kinds = ClipTagCleaner.generals.map { general in
        // Nobody says 一顆海鮮 or 一頭魚.
        let classifiers = ["海鮮": "[碗盤份]", "魚": "[隻條尾群碗盤份塊片]"][general.zh] ?? "[隻頭條尾群碗盤份杯瓶塊片顆]"
        return ("(\(number)\(classifiers))\(anyOf(Array(general.kindsZH)))(?=$|[，。、；,.]|[在正從向於的和與及停站坐趴躺飛游躍跳走]|模型)", general.zh)
    }

    /// The longest first: 柯基犬 before 柯基.
    private static func anyOf(_ words: [String]) -> String {
        "(?:" + words.sorted { ($0.count, $0) > ($1.count, $1) }.joined(separator: "|") + ")"
    }

    private static func anyOf(_ words: Set<String>) -> String { anyOf(Array(words)) }

    /// The first match, if it is before anything that matches `end`. Nil when there is nothing to replace.
    private static func replacing(_ pattern: String, with template: String, in text: String, before end: String) -> String? {
        let end = text.range(of: end, options: .regularExpression)?.lowerBound ?? text.endIndex
        guard let match = text.range(of: pattern, options: .regularExpression), match.upperBound <= end else { return nil }
        return text.replacingOccurrences(of: pattern, with: template, options: .regularExpression, range: match)
    }

    private static func count(_ pattern: String, in text: String) -> Int {
        (try? NSRegularExpression(pattern: pattern))?.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text)) ?? 0
    }
}
