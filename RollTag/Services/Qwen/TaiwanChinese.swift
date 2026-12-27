import Foundation

/// Turns Simplified Chinese into Taiwan's Traditional, and leaves text that is already Traditional alone.
enum TaiwanChinese {
    static func converted(_ text: String) -> String { converted([text])[0] }

    /// Texts that belong together, such as a caption and its tags: what one shows about the script holds for all.
    static func converted(_ texts: [String]) -> [String] {
        // 后, 里, 面, 干… are Traditional characters too, so only a character Taiwan does not use says that a text is
        // Simplified.
        let all = texts.joined()
        let isSimplified = all.contains(where: isOnlySimplified) && !all.contains(where: isOnlyTraditional)
        return texts.map { withTaiwanWords(isSimplified ? transformed($0, "Hans-Hant") : traditional($0)) }
    }

    private static func traditional(_ text: String) -> String {
        guard text.contains(where: isOnlySimplified) else { return text }
        // A stray one (着) in a Traditional sentence: converting the whole would also change correct words, such as
        // 欄杆 into 欄桿.
        if text.contains(where: isOnlyTraditional) {
            return String(text.map { isOnlySimplified($0) ? Character(transformed(String($0), "Hans-Hant")) : $0 })
        }
        return transformed(text, "Hans-Hant")
    }

    // MARK: - Characters

    /// Characters Big5 has, although in Taiwan next to nobody writes them. Without those that are also family or place
    /// names, such as 涂, 恒 and 淀.
    private static let simplified = Set("""
        儿听坏帘挂虫荐愿扑筑万与价优体党凄厂厘吨圣复宁岭庄异怀怜惊扰据机极构柜栖棱气泞洁洒洼瓮痒确离种篱网羡肮胜腊\
        苹茧蚕蜡蝎触赶踊适忏昵炖蚝
        """)

    private static func isOnlySimplified(_ character: Character) -> Bool {
        if simplified.contains(character) { return true }
        // Big5 is the list of the characters Taiwan uses.
        let text = String(character)
        guard isHan(character), !text.canBeConverted(to: big5) else { return false }
        return transformed(text, "Hans-Hant") != text
    }

    private static func isOnlyTraditional(_ character: Character) -> Bool {
        let text = String(character)
        guard isHan(character), text.canBeConverted(to: big5) else { return false }
        return transformed(text, "Hant-Hans") != text
    }

    private static func isHan(_ character: Character) -> Bool {
        character.unicodeScalars.count == 1 && character.unicodeScalars.first!.properties.isIdeographic
    }

    private static func transformed(_ text: String, _ transform: String) -> String {
        let result = NSMutableString(string: text)
        return CFStringTransform(result, nil, transform as CFString, false) ? result as String : text
    }

    private static let big5 = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosChineseTrad.rawValue))
    )

    // MARK: - Words

    /// Other forms of the same character. Someone who types 群 has to find 一羣人.
    private static let variants: [Character: Character] = [
        "羣": "群", "裏": "裡", "綫": "線", "衞": "衛", "啓": "啟", "峯": "峰", "牀": "床",
    ]

    /// Words whose characters are all used in Taiwan, but not in these words. The system's conversion misses some of them
    /// too. What stands before and after keeps other words out: 十公里面積, 歌手表演, 控制作業, 皇后面前.
    private static let words: [(NSRegularExpression, String)] = [
        ("(?<![皇太王母天影歌帝元武呂賢蜂蟻黑白將])(?:后(?=\\p{Han})|(?<=\\p{Han})后)(?![冠宮宫妃羿里豐土稷])", "後"),
        ("(?<=[0-9一二三四五六七八九十兩幾數今明整]天)后", "後"),
        ("(?<![0-9公英華海鄰千萬百十一二三四五六七八九兩半數幾])里(?=[面頭邊])", "裡"),
        ("(?<=[這那哪家屋房手心夜車碗杯盒嘴懷子城])里(?![長民程鄉雅])", "裡"),
        ("(?<=[0-9一二三四五六七八九十兩幾百千每這那])只(?![是有能要會剩在])", "隻"),
        ("(?<![若相天欄枝樹])干(?=[燥淨草枯旱杯果貨洗])", "乾"),
        ("(?<=[餅萄風曬晒烘擦吹肉魚豆])干(?![擾涉預])", "乾"),
        ("(?<=[樹枝主骨])干(?![擾涉預])", "幹"),
        ("(?<!若)干(?=[活部])", "幹"),
        ("(?<=[放輕蓬寬肉])松(?![鼠樹果針子山])", "鬆"),
        ("松(?=[散軟弛緊])", "鬆"),
        ("復(?=[雜])|(?<=重)復", "複"),
        ("(?<![恢修])復(?=制(?!度))", "複"),
        ("(?<=複)制", "製"),
        ("(?<![控體抑管限機節編強專])制(?=[作造成])(?!作[業用為物])", "製"),
        ("(?<=[木皮竹石鐵銅革])制(?![度式服])|(?<=手工)制", "製"),
        ("丰(?=[富收盛滿])", "豐"),
        ("云(?=[朵海霧層彩])|(?<=[天朵片]白|[烏多])云", "雲"),
        ("(?<=[合吞兼歸])并", "併"),
        ("并", "並"),
        ("(?<![醫學先])姜(?=[茶片汁餅])|(?<=(?<![醫學先])生)姜(?!太)", "薑"),
        ("(?<![歌選對高新助水國]手)(?<=[手鐘腕])表(?![現演示達態情明面決述])", "錶"),
        ("余(?=[暉光])|(?<=[剩多其業])余", "餘"),
        ("秋千", "鞦韆"),
        ("蕩(?=鞦韆)", "盪"),
        ("(?<![上中下])游(?=[客行樂戲覽艇])|(?<=[旅郊導])游", "遊"),
        ("(?<![上下裡里外對表平封])面(?=包(?![含著裝圍括覆裹]))", "麵"),
        ("(?<![方畫層全對])面(?=條(?!件))|(?<=[拉泡炒])面(?!前)", "麵"),
        ("(?<![批核獲])准(?=[備確時])|(?<=[標瞄對精])准", "準"),
        ("(?<=[戰奮決格打])斗|(?<!北)斗(?=牛)", "鬥"),
        ("(?<!山)谷(?=[倉物])|(?<=稻)谷", "穀"),
        ("(?<=特|(?<!大)象)征(?!服)", "徵"),
        ("咸(?=[菜魚蛋])", "鹹"),
        ("胡(?=[鬚須])", "鬍"),
        ("(?<=鬍)須", "鬚"),
        ("系(?=鞋|領帶|安全帶)", "繫"),
        ("喂(?=[食養飽奶魚鳥貓狗])", "餵"),
        ("(?<=[頭捲])發(?![現生出展射動光表行放言佈布])", "髮"),
        ("(?<=[春蛋花])卷|卷(?=髮)", "捲"),
    ].map { (try! NSRegularExpression(pattern: $0), $1) }

    private static func withTaiwanWords(_ text: String) -> String {
        let result = NSMutableString(string: String(text.map { variants[$0] ?? $0 }))
        for (word, replacement) in words {
            word.replaceMatches(in: result, range: NSRange(location: 0, length: result.length), withTemplate: replacement)
        }
        return result as String
    }
}
