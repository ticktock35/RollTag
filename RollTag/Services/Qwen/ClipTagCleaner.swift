import Foundation
import NaturalLanguage

/// Cleans the model's tags. Every rule looks at a whole tag, or at a word at its start or end, never at characters in
/// the middle of one: 婦女館 is a building, 鱷魚 is not a fish.
enum ClipTagCleaner {
    static func cleaned(_ tags: [ClipDescription.Tag]) -> [ClipDescription.Tag] {
        var result: [ClipDescription.Tag] = []
        var seen = Set<String>()
        for tag in tags {
            var zh = TaiwanChinese.converted(tag.zh.trimmingCharacters(in: trimmed))
            var en = tag.en?.trimmingCharacters(in: trimmed)
            if en?.isEmpty == true { en = nil }
            guard !zh.isEmpty, zh.count <= 16 else { continue }
            // First: Shiba Inu is written like a name.
            if let general = general(zh, en) {
                (zh, en) = (general.zh, en == nil ? nil : general.en)
            } else if isSetting(zh, en) || isPlace(zh) || en.map(isName(english:)) == true {
                continue
            } else if let person = person(zh, en) {
                (zh, en) = (person.zh, en == nil ? nil : person.en)
            }
            guard seen.insert(zh.lowercased()).inserted else { continue }
            result.append(.init(zh: zh, en: en))
        }
        return result
    }

    private static let trimmed = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "#,.;:\"'，。、；：「」"))

    // MARK: - Indoors and outdoors: `setting` decides

    private static let settings: Set<String> = [
        "室內", "戶外", "室外", "屋內", "屋外", "室內場景", "戶外場景", "室內空間", "室內環境", "戶外環境", "室內戶外", "室內室外",
        "indoor", "indoors", "outdoor", "outdoors", "indoor scene", "outdoor scene", "indoor setting",
        "outdoor setting", "indoor space", "outdoor space", "indoor environment", "outdoor environment",
    ]

    private static func isSetting(_ zh: String, _ en: String?) -> Bool {
        settings.contains(zh.lowercased()) || en.map { settings.contains($0.lowercased()) } == true
    }

    // MARK: - Gender and age

    /// Someone in a picture stays findable, as 人 and "person": that there is a person is certain, the rest is a guess.
    private static func person(_ zh: String, _ en: String?) -> (zh: String, en: String)? {
        let general = generalPerson(zh)
        guard general != nil || en.map(isPerson(english:)) == true else { return nil }
        // 微笑 for "smiling woman" says nothing about who; 黑衣人 for "man in black" does.
        let personZH = general ?? (actionsZH.contains(zh) ? zh : "人")
        return (personZH, personZH == "人" ? "person" : en.map(generalPerson(english:)) ?? "person")
    }

    /// The whole tag.
    static let peopleZH: Set<String> = [
        "男", "女", "男性", "女性", "男生", "女生", "男士", "女士", "兒童", "孩子", "兒子", "女兒", "父親", "母親", "爸爸", "媽媽",
        "爺爺", "奶奶", "祖父", "祖母", "成人", "成年人", "大人", "青年", "年輕人", "青少年", "少年", "少女", "老人", "老年人", "長者",
        "長輩", "中年人", "嬰兒", "幼兒", "嬰幼兒", "肌肉男", "美女", "帥哥", "夫妻", "情侶", "母子", "母女", "父子", "父女",
        "男女", "夫婦", "婦女", "小朋友", "寶寶", "老人家", "男童", "女童",
    ]
    /// Also at the start or end of a longer tag: 女子高跟鞋, 戴帽子的男人.
    static let peopleWordsZH = [
        "男子", "女子", "男人", "女人", "男孩", "女孩", "婦人", "小孩", "孩童", "幼童",
    ]
    /// 女子 and 女人 also name a kind of event or place: 女人街.
    private static let peopleExceptionsZH = ["排球", "籃球", "足球", "壘球", "網球", "桌球", "羽球", "高中", "中學", "學校", "大學", "監獄", "街", "市場"]

    /// Left in place when the word for the person makes way for 人. After any other word 人 stands alone.
    private static let actionsZH: Set<String> = [
        "行走", "走路", "走動", "散步", "奔跑", "跑步", "慢跑", "跳舞", "跳躍", "唱歌", "騎車", "騎馬", "騎單車", "騎自行車", "滑雪", "滑冰",
        "溜冰", "游泳", "衝浪", "潛水", "划船", "釣魚", "登山", "爬山", "健行", "露營", "野餐", "運動", "做瑜伽", "吃飯", "用餐", "喝茶",
        "喝咖啡", "喝酒", "做飯", "烹飪", "拍照", "自拍", "攝影", "微笑", "大笑", "哭泣", "睡覺", "休息", "閱讀", "看書", "寫字", "畫畫",
        "玩耍", "玩水", "玩雪", "購物", "聊天", "交談", "工作", "祈禱", "站立", "坐著", "躺著", "揮手", "擁抱", "講電話", "滑手機",
    ]
    private static let bodyZH: Set<String> = ["的手", "的臉", "的腳", "的背影", "的側臉"]
    private static let ageZH = ["年輕", "中年", "年長", "年老", "小", "老"]

    /// 女子行走 → 人行走, 奔跑的小孩 → 奔跑的人, 女子 → 人. Nil for anything that is not about a person.
    private static func generalPerson(_ zh: String) -> String? {
        for word in peopleZH.union(peopleWordsZH) {
            if zh.hasSuffix("的" + word), actionsZH.contains(String(zh.dropLast(word.count + 1))) {
                return zh.dropLast(word.count) + "人"
            }
            guard zh.hasPrefix(word) else { continue }
            let rest = String(zh.dropFirst(word.count))
            if actionsZH.contains(rest) || bodyZH.contains(rest) { return "人" + rest }
        }
        if isPerson(zh) { return "人" }
        // 小男孩, 年輕女性.
        guard let age = ageZH.first(where: zh.hasPrefix) else { return nil }
        return generalPerson(String(zh.dropFirst(age.count)))
    }

    private static func isPerson(_ zh: String) -> Bool {
        if peopleZH.contains(zh) { return true }
        return peopleWordsZH.contains { word in
            if zh.hasSuffix(word) { return true }
            guard zh.hasPrefix(word) else { return false }
            let rest = zh.dropFirst(word.count)
            return !peopleExceptionsZH.contains { rest.hasPrefix($0) }
        }
    }

    private static let peopleEN: Set<String> = [
        "man", "men", "woman", "women", "male", "males", "female", "females", "boy", "boys", "girl", "girls", "lady",
        "ladies", "gentleman", "gentlemen", "guy", "guys", "child", "children", "kid", "kids", "baby", "babies",
        "infant", "infants", "toddler", "toddlers", "teen", "teens", "teenager", "teenagers", "adult", "adults",
        "elder", "elders", "elderly", "senior", "seniors", "mother", "father", "mom", "dad", "grandmother",
        "grandfather", "son", "daughter", "husband", "wife", "couple",
    ]
    private static let afterPersonEN: Set<String> = ["in", "with", "on", "at", "by", "near", "and"]
    private static let notActionsEN: Set<String> = ["clothing", "building", "painting", "drawing", "wedding"]

    /// The person is what the tag is about: "smiling woman", "child running", "man in black". Not "baby carriage",
    /// "man-made lake" or "women's clothing".
    private static func isPerson(english: String) -> Bool {
        let words = english.lowercased().split(separator: " ").map(String.init)
        return words.indices.contains { index in
            guard peopleEN.contains(words[index]) else { return false }
            guard index + 1 < words.count else { return true }
            return afterPersonEN.contains(words[index + 1]) || isAction(words[index + 1])
        }
    }

    private static func isAction(_ word: String) -> Bool { word.hasSuffix("ing") && !notActionsEN.contains(word) }

    private static let ageEN: Set<String> = [
        "young", "old", "little", "elderly", "senior", "adult", "teenage", "middle-aged", "male", "female",
    ]

    /// "elderly man strolling" → "person strolling", "smiling woman" → "smiling person", "man with dog" → "person".
    private static func generalPerson(english: String) -> String {
        var words = english.lowercased().split(separator: " ").map(String.init)
        guard words.contains(where: { word in peopleEN.contains(where: { word == $0 || word == $0 + "'s" }) }) else {
            return english
        }
        while words.count > 1, ageEN.contains(words[0]) { words.removeFirst() }
        guard words.count == 2 else { return "person" }
        if peopleEN.contains(words[0]), isAction(words[1]) { return "person " + words[1] }
        if isAction(words[0]), peopleEN.contains(words[1]) { return words[0] + " person" }
        if words[0].hasSuffix("'s") { return "person's " + words[1] }
        return "person"
    }

    // MARK: - Names of people and places

    /// Country and region names in both languages, from the system.
    private static let regions: (zh: Set<String>, en: Set<String>) = {
        let codes = Locale.Region.isoRegions.map(\.identifier).filter { $0.count == 2 }
        func names(_ id: String) -> Set<String> {
            let locale = Locale(identifier: id)
            return Set(codes.compactMap { locale.localizedString(forRegionCode: $0) })
        }
        return (names("zh_Hant_TW").union(["臺灣", "北韓", "英格蘭", "蘇格蘭", "威爾斯"]), names("en_US").union(["England", "Scotland", "Wales"]))
    }()

    private static let citiesZH: Set<String> = [
        "臺北", "台北", "新北", "桃園", "臺中", "台中", "臺南", "台南", "高雄", "花蓮", "臺東", "台東", "宜蘭", "墾丁", "九份", "東京",
        "大阪", "京都", "奈良", "神戶", "名古屋", "橫濱", "鎌倉", "札幌", "小樽", "函館", "旭川", "富良野", "美瑛", "稚內", "福岡", "沖繩",
        "北海道", "首爾", "釜山", "濟州島", "曼谷", "清邁", "普吉島", "河內", "胡志明市", "吉隆坡", "峇里島", "上海", "北京", "廣州", "深圳",
        "杭州", "成都", "雪梨", "墨爾本", "奧克蘭", "倫敦", "巴黎", "羅馬", "米蘭", "威尼斯", "柏林", "慕尼黑", "維也納", "布拉格",
        "巴塞隆納", "馬德里", "里斯本", "雅典", "伊斯坦堡", "杜拜", "阿姆斯特丹", "布魯塞爾", "蘇黎世", "哥本哈根", "斯德哥爾摩", "奧斯陸",
        "赫爾辛基", "羅瓦涅米", "紐約", "洛杉磯", "舊金山", "芝加哥", "北歐",
    ]
    /// 東京塔 and 曼谷街頭 name the place as much as 東京 does; 大阪燒 does not.
    private static let afterCityZH: Set<String> = [
        "市", "市區", "塔", "鐵塔", "街頭", "街景", "夜景", "市景", "天際線", "港", "灣", "車站", "機場", "大教堂",
    ]

    /// Sights the lists above and the name recognizer miss. Only ones the model came up with or is likely to.
    private static let sights: Set<String> = [
        "阿里山", "日月潭", "太魯閣", "玉山", "陽明山", "合歡山", "台北101", "臺北101", "富士山", "清水寺", "淺草寺", "金閣寺", "嚴島神社",
        "伏見稻荷大社", "萬里長城", "艾菲爾鐵塔", "自由女神像",
        "alishan", "sun moon lake", "taroko", "yushan", "yangmingshan", "hehuanshan", "taipei 101", "kiyomizu-dera",
        "kiyomizudera", "senso-ji", "sensoji", "kinkaku-ji", "kinkakuji", "itsukushima shrine", "fushimi inari", "eiffel tower",
        "statue of liberty",
    ]

    private static func isPlace(_ zh: String) -> Bool {
        if regions.zh.contains(zh) || citiesZH.contains(zh) || sights.contains(zh) { return true }
        return citiesZH.contains { zh.hasPrefix($0) && afterCityZH.contains(String(zh.dropFirst($0.count))) }
    }

    /// Written like names, but things anyone can point at.
    private static let notNames: Set<String> = ["milky way", "northern lights", "aurora borealis", "christmas tree"]
    private static let geographyEN: Set<String> = ["Mount", "Mt.", "Lake"]

    private static func isName(english: String) -> Bool {
        if regions.en.contains(english) || sights.contains(english.lowercased()) { return true }
        // Ordinary tags are in lower case, and on those the name recognizer only guesses.
        guard english.contains(where: \.isUppercase), !notNames.contains(english.lowercased()) else { return false }
        let words = english.split(separator: " ").map(String.init)
        if words.count > 1, geographyEN.contains(words[0]), words[1].first?.isUppercase == true { return true }
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = english
        let all = english.startIndex..<english.endIndex
        tagger.setLanguage(.english, range: all)
        var isName = false
        tagger.enumerateTags(
            in: all, unit: .word, scheme: .nameType, options: [.omitWhitespace, .omitPunctuation, .joinNames]
        ) { kind, range in
            // Only when the name is all there is. One word taken for a person is mostly a brand on a sign.
            if range == all {
                isName = kind == .placeName || (kind == .personalName && words.count > 1)
            }
            return false
        }
        return isName
    }

    // MARK: - Kinds of animals and food

    struct General {
        var zh: String
        var en: String
        var kindsZH: Set<String>
        var kindsEN: Set<String>
    }

    /// The model names a kind more precisely than it can see it. Only these, and only as a whole tag.
    static let generals: [General] = [
        .init(zh: "鯨魚", en: "whale",
              kindsZH: ["藍鯨", "座頭鯨", "大翅鯨", "抹香鯨", "虎鯨", "殺人鯨", "灰鯨", "小鬚鯨", "長鬚鯨", "白鯨"],
              kindsEN: ["blue whale", "humpback whale", "humpback", "sperm whale", "killer whale", "orca", "gray whale",
                        "grey whale", "minke whale", "fin whale", "beluga", "beluga whale"]),
        .init(zh: "鯊魚", en: "shark",
              kindsZH: ["大白鯊", "鯨鯊", "虎鯊", "錘頭鯊", "雙髻鯊"],
              kindsEN: ["great white shark", "whale shark", "tiger shark", "hammerhead shark"]),
        .init(zh: "狗", en: "dog",
              kindsZH: ["柴犬", "秋田犬", "哈士奇", "黃金獵犬", "拉布拉多", "拉布拉多犬", "貴賓犬", "柯基", "柯基犬", "吉娃娃", "臘腸狗",
                        "臘腸犬", "鬥牛犬", "法國鬥牛犬", "邊境牧羊犬", "德國牧羊犬", "博美", "博美犬", "雪納瑞", "米格魯"],
              kindsEN: ["shiba inu", "akita", "husky", "siberian husky", "golden retriever", "labrador",
                        "labrador retriever", "poodle", "corgi", "chihuahua", "dachshund", "bulldog", "french bulldog",
                        "border collie", "german shepherd", "pomeranian", "schnauzer", "beagle"]),
        .init(zh: "貓", en: "cat",
              kindsZH: ["波斯貓", "暹羅貓", "布偶貓", "英國短毛貓", "美國短毛貓", "緬因貓", "蘇格蘭摺耳貓"],
              kindsEN: ["persian cat", "siamese cat", "ragdoll", "ragdoll cat", "british shorthair",
                        "american shorthair", "maine coon", "scottish fold"]),
        .init(zh: "鳥", en: "bird",
              kindsZH: ["海鷗", "麻雀", "烏鴉", "鴿子", "老鷹", "白鷺", "白鷺鷥", "燕子", "喜鵲", "鸕鶿", "魚鷹"],
              kindsEN: ["seagull", "seagulls", "gull", "gulls", "sparrow", "crow", "raven", "pigeon", "pigeons", "eagle",
                        "hawk", "egret", "swallow", "magpie", "cormorant", "osprey"]),
        .init(zh: "魚", en: "fish",
              kindsZH: ["鮭魚", "鮪魚", "鯖魚", "鯛魚", "鱒魚", "鱈魚", "鰻魚", "秋刀魚", "比目魚", "錦鯉", "鯉魚", "藍鯖"],
              kindsEN: ["salmon", "tuna", "mackerel", "sea bream", "trout", "cod", "eel", "saury", "flounder", "koi",
                        "carp"]),
        .init(zh: "螃蟹", en: "crab",
              kindsZH: ["帝王蟹", "松葉蟹", "毛蟹", "雪蟹", "花蟹"],
              kindsEN: ["king crab", "snow crab", "hairy crab"]),
        .init(zh: "海鮮", en: "seafood",
              kindsZH: ["海膽", "魚子醬", "鮑魚", "干貝", "扇貝", "牡蠣", "生蠔"],
              kindsEN: ["sea urchin", "caviar", "abalone", "scallop", "scallops", "oyster", "oysters"]),
        .init(zh: "水果", en: "fruit",
              kindsZH: ["蛇果", "火龍果", "紅毛丹", "山竹", "百香果", "哈密瓜", "釋迦", "楊桃"],
              kindsEN: ["snake fruit", "salak", "dragon fruit", "rambutan", "mangosteen", "passion fruit", "cantaloupe",
                        "hami melon", "custard apple", "star fruit"]),
        .init(zh: "麵", en: "noodles",
              kindsZH: ["拉麵", "烏龍麵", "蕎麥麵", "義大利麵", "河粉", "米粉"],
              kindsEN: ["ramen", "udon", "udon noodles", "soba", "soba noodles", "spaghetti", "pasta", "pho",
                        "rice noodles"]),
        .init(zh: "酒", en: "alcoholic drink",
              kindsZH: ["清酒", "日本清酒", "日本酒", "白葡萄酒", "紅葡萄酒", "白酒", "紅酒", "威士忌", "香檳", "燒酒", "琴酒"],
              kindsEN: ["sake", "japanese sake", "white wine", "red wine", "whisky", "whiskey", "champagne", "shochu",
                        "gin"]),
        .init(zh: "肉", en: "meat",
              kindsZH: ["和牛", "五花肉", "牛舌", "沙朗牛排", "菲力牛排", "羊排", "豬排"],
              kindsEN: ["wagyu", "wagyu beef", "pork belly", "beef tongue", "sirloin", "lamb chop", "pork cutlet"]),
    ]

    /// For the words the rules put in place of others, and which are mostly too short for the keyword dictionary.
    static func english(for zh: String) -> String? {
        zh == "人" ? "person" : generals.first { $0.zh == zh }?.en
    }

    private static func general(_ zh: String, _ en: String?) -> (zh: String, en: String)? {
        let en = en?.lowercased()
        return generals
            .first { $0.kindsZH.contains(zh) || en.map($0.kindsEN.contains) == true }
            .map { ($0.zh, $0.en) }
    }
}
