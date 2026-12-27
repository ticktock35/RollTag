import AVFoundation
import CoreGraphics
import ImageIO
import XCTest
@testable import RollTag

/// Reading and cleaning what the local model answers. No model is run.
final class ClipDescriptionTests: XCTestCase {
    private func answer(
        zh: [String] = ["海", "人"], en: [String] = ["ocean", "person"], setting: String = "outdoor",
        captionZH: String = "一個人站在海邊。"
    ) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: [
            "caption_en": "A person stands by the sea.", "caption_zh": captionZH, "setting": setting,
            "tags_en": en, "tags_zh": zh,
        ]), as: UTF8.self)
    }

    private func cleaned(_ zh: String, _ en: String? = nil) -> [String] {
        ClipTagCleaner.cleaned([.init(zh: zh, en: en)]).flatMap { [$0.zh, $0.en].compactMap { $0 } }
    }

    // MARK: - Reading

    func testReadsTheFirstCompleteObject() throws {
        let json = try answer()
        for text in [json, "```json\n\(json)\n```", "Sure! {not json \(json)", json + "\n" + json, "{ \"a\": \(json)"] {
            let result = try XCTUnwrap(ClipDescription(answer: text), text)
            XCTAssertEqual(result.captionZH, "一個人站在海邊。")
            XCTAssertEqual(result.setting, .outdoor)
            XCTAssertEqual(result.tags, [.init(zh: "海", en: "ocean"), .init(zh: "人", en: "person")])
        }
        XCTAssertEqual(ClipDescription.firstObject(in: #"x {"a":"}{\"","b":{}} y"#), #"{"a":"}{\"","b":{}}"#)
    }

    func testUnusableAnswers() throws {
        let good = try answer()
        for text in [
            "", "no", String(good.dropLast()), "[1]", "{}",
            good.replacingOccurrences(of: "\"outdoor\"", with: "\"sideways\""),
            good.replacingOccurrences(of: "\"outdoor\"", with: "3"),
            good.replacingOccurrences(of: "\"caption_zh\"", with: "\"caption\""),
            good.replacingOccurrences(of: "\"tags_zh\"", with: "\"tags\""),
            good.replacingOccurrences(of: "\"A person stands by the sea.\"", with: "3"),
            good.replacingOccurrences(of: "[\"ocean\",\"person\"]", with: "\"ocean, person\""),
            good.replacingOccurrences(of: "[\"ocean\",\"person\"]", with: "[\"ocean\",1]"),
            try answer(captionZH: "  "),
        ] {
            XCTAssertNil(ClipDescription(answer: text), text)
        }
    }

    /// What the model is asked for now: a sentence in both languages, tags in Chinese.
    func testAnswerToTheCurrentPrompt() throws {
        let result = try XCTUnwrap(ClipDescription(
            answer: #"{"caption_en": " A person stands by the sea.", "caption_zh": "一位女士站在海邊。", "setting": "outdoor", "tags_zh": ["海", "防波堤"]}"#
        ))
        XCTAssertEqual(result.captionEN, "A person stands by the sea.")
        XCTAssertEqual(result.captionZH, "一個人站在海邊。")
        XCTAssertEqual(result.tags, [.init(zh: "海"), .init(zh: "防波堤")])
        let prompt = ClipPrompt.text(frameCount: 1)
        let keys = try ["caption_en", "caption_zh", "setting", "tags_zh"].map { try XCTUnwrap(prompt.range(of: "\"\($0)\":")).lowerBound }
        XCTAssertEqual(keys, keys.sorted(), "the English sentence comes first")
        XCTAssertFalse(prompt.contains("tags_en"))
    }

    /// Most tags in English, or none at all: asked again instead of kept.
    func testTagsHaveToBeChinese() throws {
        for tags in [["box", "map", "people"], ["Herbalife", "box", "牆"], [], ["", " "], ["123", "456"]] {
            XCTAssertNil(ClipDescription(answer: try answer(zh: tags, en: [])), "\(tags)")
        }
        for tags in [["Herbalife", "箱子", "地圖"], ["Oriental Kitchen", "鹽蛋麵"], ["T恤"]] {
            XCTAssertEqual(ClipDescription(answer: try answer(zh: tags, en: []))?.tags.map(\.zh), tags)
        }
    }

    func testAnswerWithoutEnglish() throws {
        let result = try XCTUnwrap(ClipDescription(
            answer: #"{"caption_zh": "一個人站在海邊。", "setting": "outdoor", "tags_zh": ["海", "防波堤", "人", "海鷗", "白色桌椅"]}"#
        ))
        XCTAssertEqual(result.captionZH, "一個人站在海邊。")
        XCTAssertEqual(result.captionEN, "")
        XCTAssertEqual(result.tags, ["海", "防波堤", "人", "鳥", "白色桌椅"].map { .init(zh: $0) })
        XCTAssertEqual(result.assignments(catalog: .bundled).map(\.identityKey), [
            "place/outdoor", "nature/ocean", "custom/防波堤", "custom/breakwater", "custom/人", "custom/person", "animals/bird",
            "custom/白色桌椅",
        ])
    }

    /// An entry of its own, or nothing: not put together from parts (白色 + 桌椅), and never spelled as it sounds.
    func testEnglishOnlyComesFromAnExactEntry() {
        XCTAssertEqual(ClipDescription.english(for: "太陽眼鏡"), "sunglasses")
        for word in ["白色桌椅", "恆泰號匾額", "木製鞦韆架"] {
            XCTAssertFalse(StockKeywordExpander.dictionaryEnglishKeywords(word).isEmpty && StockKeywordExpander.romanizedStockKeyword(word) == nil)
            XCTAssertNil(ClipDescription.english(for: word), word)
        }
        for general in ClipTagCleaner.generals { XCTAssertEqual(ClipDescription.english(for: general.zh), general.en) }
    }

    private actor Answers {
        var prompts: [String] = []
        var left: [String]
        init(_ left: [String]) { self.left = left }
        func next(_ prompt: String) -> String {
            prompts.append(prompt)
            return left.removeFirst()
        }
    }

    func testAsksOnceMoreThenFails() async throws {
        let good = try answer()
        let model = URL(fileURLWithPath: "/nowhere")
        let second = Answers(["{", good])
        let result = try await ClipDescriber.describe([], model: model) { prompt, _, _ in await second.next(prompt) }
        XCTAssertEqual(result.tags.count, 2)
        let prompts = await second.prompts
        XCTAssertEqual(prompts.count, 2)
        XCTAssertNotEqual(prompts[0], prompts[1], "the same question would get the same answer")

        let never = Answers(["{", "{", good])
        do {
            _ = try await ClipDescriber.describe([], model: model) { prompt, _, _ in await never.next(prompt) }
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error is ClipDescriber.Failure)
        }
        let asked = await never.prompts.count
        XCTAssertEqual(asked, 2)
    }

    // MARK: - Tags

    func testBlanksDuplicatesAndPunctuation() {
        let tags = ClipTagCleaner.cleaned([
            .init(zh: " 海 ", en: "ocean"), .init(zh: "", en: "x"), .init(zh: "  ", en: nil), .init(zh: "海", en: "sea"),
            .init(zh: "#雪。", en: " "), .init(zh: String(repeating: "長", count: 17), en: nil),
        ])
        XCTAssertEqual(tags, [.init(zh: "海", en: "ocean"), .init(zh: "雪", en: nil)])
    }

    func testDifferentCountsKeepOnlyChinese() throws {
        let result = try XCTUnwrap(ClipDescription(answer: answer(zh: ["海", "人", "船"], en: ["ocean", "boat"])))
        XCTAssertEqual(result.tags, [.init(zh: "海"), .init(zh: "人"), .init(zh: "船")])
        let written = result.assignments(catalog: TagCatalog(categories: []))
        XCTAssertFalse(written.contains { $0.value == "boat" || $0.value == "ocean" }, "\(written)")
    }

    func testGenderAndAgeBecomeAPerson() {
        for (zh, en) in [
            ("女子", "woman"), ("男人", "man"), ("小孩", "child"), ("老人", "elderly"), ("兒童", "children"), ("情侶", "couple"),
            ("年輕女子", "young woman"), ("年輕女性", "young female"), ("黑衣人", "man in black"), ("男子與狗", "man with dog"),
            ("女子", "beauty"),
        ] {
            XCTAssertEqual(cleaned(zh, en), ["人", "person"], zh)
        }
        XCTAssertEqual(cleaned("女人"), ["人"])
        for (zh, en, person, personEN) in [
            ("女子行走", "woman walking", "人行走", "person walking"), ("老人散步", "elderly man strolling", "人散步", "person strolling"),
            ("奔跑的小孩", "running child", "奔跑的人", "running person"), ("小男孩奔跑", "little boy running", "人奔跑", "person running"),
            ("微笑", "smiling woman", "微笑", "smiling person"), ("女士的手", "woman's hand", "人的手", "person's hand"),
        ] {
            XCTAssertEqual(cleaned(zh, en), [person, personEN], zh)
        }
        XCTAssertEqual(
            ClipTagCleaner.cleaned([
                .init(zh: "人", en: "person"), .init(zh: "女子", en: "woman"), .init(zh: "海", en: "sea"), .init(zh: "小孩們", en: "kids"),
            ]),
            [.init(zh: "人", en: "person"), .init(zh: "海", en: "sea")]
        )
        // The same characters inside other words.
        for (zh, en) in [
            ("人", "person"), ("人群", "crowd"), ("婦女館", "women's museum"), ("女子排球", "women's volleyball"),
            ("嬰兒車", "baby carriage"), ("女子高中", "girls' high school"), ("女人街", "Ladies Market"), ("人工湖", "man-made lake"), ("老人與海", "book"), ("童裝", "kids clothing"),
        ] {
            XCTAssertEqual(cleaned(zh, en), [zh, en], zh)
        }
    }

    func testNamesOfPeopleAndPlacesAreDropped() {
        for (zh, en) in [
            ("日本", "Japan"), ("東京", "Tokyo"), ("東京塔", "Tokyo Tower"), ("芬蘭", nil), ("山", "Mount Fuji"),
            ("巴黎街頭", nil), ("阿里山", "Alishan"), ("清水寺", "Kiyomizu-dera"), ("森林鐵路", "Alishan"),
        ] as [(String, String?)] {
            XCTAssertEqual(cleaned(zh, en), [], zh)
        }
        for (zh, en) in [
            ("大阪燒", "okonomiyaki"), ("塔", "tower"), ("極光", "northern lights"), ("銀河", "Milky Way"),
            ("清水", "clear water"), ("寺廟", "temple"), ("日式料理", "japanese food"), ("聖誕樹", "Christmas tree"),
        ] {
            XCTAssertEqual(cleaned(zh, en), [zh, en], zh)
        }
    }

    func testKindsBecomeGeneralWords() {
        for (zh, en, general, generalEN) in [
            ("藍鯨", "blue whale", "鯨魚", "whale"), ("柴犬", "Shiba Inu", "狗", "dog"), ("海鷗", "seagull", "鳥", "bird"),
            ("蛇果", "snake fruit", "水果", "fruit"), ("帝王蟹", "king crab", "螃蟹", "crab"),
        ] {
            XCTAssertEqual(cleaned(zh, en), [general, generalEN], zh)
        }
        XCTAssertEqual(cleaned("座頭鯨"), ["鯨魚"])
        XCTAssertEqual(
            ClipTagCleaner.cleaned([.init(zh: "藍鯨", en: "blue whale"), .init(zh: "鯨魚", en: "whale")]).count, 1
        )
        for (zh, en) in [
            ("鱷魚", "crocodile"), ("魚缸", "fish tank"), ("鮪魚罐頭", "canned tuna"), ("熱狗", "hot dog"), ("章魚", "octopus"),
            ("狗屋", "doghouse"), ("海鷗餐廳", "seagull restaurant"),
        ] {
            XCTAssertEqual(cleaned(zh, en), [zh, en], zh)
        }
    }

    // MARK: - Caption

    func testCaptionOnePerson() {
        for (from, to) in [
            ("一位女士坐在湖邊。", "一個人坐在湖邊。"), ("一位年輕女士", "一個人"), ("兩名男子站在窗邊", "兩個人站在窗邊"), ("三名孩童坐在石階上", "三個人坐在石階上"),
            ("一個小男孩站在車站前，手拿飲料", "一個人站在車站前，手拿飲料"), ("十一名男子在門前", "十一個人在門前"), ("前景中一個孩子在奔跑", "前景中一個人在奔跑"),
            ("一位女士站在人行道上", "一個人站在人行道上"), ("一位女士與其他動物", "一個人與其他動物"), ("一位男子站在招牌前", "一個人站在招牌前"),
            ("一位女士坐在「母親」咖啡館前", "一位女士坐在「母親」咖啡館前"), ("一位女士坐在「藍天」咖啡館前", "一個人坐在「藍天」咖啡館前"),
            ("一位穿著深色上衣的「人」站在店裡，鏡中可見「人」的倒影。", "一位穿著深色上衣的人站在店裡，鏡中可見人的倒影。"),
        ] {
            XCTAssertEqual(ClipCaptionCleaner.cleaned(from), to)
            XCTAssertEqual(ClipCaptionCleaner.cleaned(to), to, "stays as it is")
        }
    }

    func testCaptionOneKind() {
        for (from, to) in [
            ("一頭藍鯨躍出海面", "一頭鯨魚躍出海面"), ("天花板下掛著一頭藍鯨模型", "天花板下掛著一頭鯨魚模型"), ("一隻柴犬坐在草地上", "一隻狗坐在草地上"),
            ("兩隻海鷗在海面飛翔", "兩隻鳥在海面飛翔"), ("一盤海膽", "一盤海鮮"), ("一位女士正在喝一杯紅酒", "一個人正在喝一杯酒"),
        ] {
            XCTAssertEqual(ClipCaptionCleaner.cleaned(from), to)
            XCTAssertEqual(ClipCaptionCleaner.cleaned(to), to, "stays as it is")
        }
    }

    /// A gender word may stay. A sentence that no longer says what it said may not.
    func testCaptionStaysAsWritten() {
        for text in [
            // More than one person, or more than one word for the same one.
            "媽媽和寶寶", "美女與野獸的海報", "爸爸和媽媽牽著孩子", "一位男士、一位女士和一個小孩走在街上", "他和她", "一個小男孩和一位男士在車內微笑",
            "一位女士站在階梯上，她看向鏡頭", "一位女士站在人群中", "一男一女走在階梯上", "一對情侶坐在長椅上", "一群人，包括兒童與成人，在列車上",
            "一個人和一位女士", "母親抱著孩子，父親拿著手機",
            // Not a number, a classifier and the word.
            "一位戴著帽子的女士，指向鏡頭", "一位長髮女子走過", "一男子站在碼頭", "一群女子在跳舞", "孩子們在雪地奔跑", "女士的手拿著杯子", "第一位女士在門前",
            // What signs say.
            "寫著父親", "牆上寫著父親", "招牌上寫著一位女士", "海報：一位女士在海邊", "一個女孩海報", "招牌寫著「女士」", "店名是「藍鯨」", "招牌上寫著「人」", "店名是「人」", "「人」字形屋頂",
            "標示一隻柴犬",
            // Part of another word.
            "一位女子排球選手", "一位女性朋友", "一名男孩子站著", "一位女子騎士", "一位女子騎馬選手", "一位女子高中生", "一名兒童節目主持人", "一場女子排球比賽", "婦女館前的廣場",
            "老人院的門口", "熱鬧的女人街", "一輛嬰兒車停在路旁", "兒童樂園的入口", "一座女子雕像", "成人票與兒童票", "人工湖旁的人行道",
            // Kinds: twice, two of them, without a number, or part of another word.
            "一個哈密瓜和哈密瓜切片", "一顆哈密瓜，旁邊的箱子裝滿哈密瓜", "一隻柴犬和一隻柯基犬", "一隻柴犬和一隻狗", "盤上有鮭魚和鮪魚。", "海鷗在海面上飛翔", "一隻鱷魚趴在岸邊", "一條鯉魚旗隨風飄揚",
            "一瓶威士忌酒", "一碗拉麵店", "一顆海膽", "一隻深色的海膽", "一頭藍鯖躍出海面", "吧檯上的清酒壺", "釋迦牟尼佛像",
            // Nothing to change.
            "人們在街上行走", "一個人和一隻狗", "一隻手握著果實 pods。",
        ] {
            XCTAssertEqual(ClipCaptionCleaner.cleaned(text), text)
        }
    }

    func testCaptionIsCleanedAfterItsScriptIs() throws {
        let result = try XCTUnwrap(ClipDescription(
            answer: #"{"caption_zh": "两名女孩坐在长椅上，旁边有一只柴犬。", "setting": "outdoor", "tags_zh": ["长椅"]}"#
        ))
        XCTAssertEqual(result.captionZH, "兩個人坐在長椅上，旁邊有一隻狗。")
    }

    // MARK: - Script

    func testSimplifiedBecomesTaiwanTraditional() {
        for (from, to) in [
            ("一个人站在海边看着日落。", "一個人站在海邊看著日落。"), ("红色汽车", "紅色汽車"), ("头发", "頭髮"), ("雪橇犬", "雪橇犬"),
            ("一羣人在屋裏", "一群人在屋裡"),
        ] {
            XCTAssertEqual(TaiwanChinese.converted(from), to)
        }
    }

    /// Every character of these is also used in Taiwan, only not in these words.
    func testSimplifiedWordsOfSharedCharacters() {
        for (from, to) in [
            ("干燥", "乾燥"), ("干扰", "干擾"), ("里面", "裡面"), ("放松", "放鬆"), ("重复", "重複"), ("丰富", "豐富"), ("云朵", "雲朵"),
            ("合并", "合併"), ("姜茶", "薑茶"), ("手表", "手錶"), ("制作", "製作"), ("后面", "後面"), ("后院", "後院"), ("余晖", "餘暉"),
            ("秋千", "鞦韆"), ("两只狗", "兩隻狗"), ("荡秋千", "盪鞦韆"), ("木制", "木製"), ("藍天白云", "藍天白雲"), ("屋子里", "屋子裡"),
            ("旅游", "旅遊"), ("面包", "麵包"), ("樹干", "樹幹"), ("准備", "準備"), ("戰斗", "戰鬥"), ("三天后", "三天後"), ("并排", "並排"), ("喂食", "餵食"),
            // In a sentence that is Traditional otherwise, only the word changes.
            ("皇后在后院蕩秋千", "皇后在後院盪鞦韆"), ("鄰里在公園里面散步", "鄰里在公園裡面散步"), ("戴著手表的歌手表演", "戴著手錶的歌手表演"),
        ] {
            XCTAssertEqual(TaiwanChinese.converted(from), to)
            XCTAssertEqual(TaiwanChinese.converted(to), to, "stays as it is")
        }
    }

    /// 云 alone can be a name; next to a Simplified caption it is a cloud.
    func testTheWholeAnswerTellsTheScript() throws {
        let simplified = try XCTUnwrap(ClipDescription(answer: answer(
            zh: ["云", "公里"], en: ["cloud", "kilometer"], captionZH: "蓝天上有云。"
        )))
        XCTAssertEqual(simplified.captionZH, "藍天上有雲。")
        XCTAssertEqual(simplified.tags.map(\.zh), ["雲", "公里"])
        let traditional = try XCTUnwrap(ClipDescription(answer: answer(zh: ["云"], en: ["Yun"], captionZH: "藍天下的招牌。")))
        XCTAssertEqual(traditional.captionZH, "藍天下的招牌。")
        XCTAssertFalse(traditional.tags.contains { $0.zh == "雲" })
    }

    func testCorrectTraditionalIsUntouched() {
        for text in [
            "皇后站在城堡後面", "一里外的村裡", "欄杆旁的樹幹", "乾燥的餅乾", "台灣的臺北", "麵包和表面", "公里", "干擾", "鐘錶與手錶",
            "北斗七星", "才剛下雪", "松樹", "吃著麵", "谷歌山谷", "只有一隻貓", "ocean 123",
            // Simplified words by chance: 手表 in 歌手表演, 里面 in 十公里面積.
            "皇后", "皇后面前", "天后宮", "鄰里", "鄰里面前", "十公里面積", "里長", "茶几", "只有", "這只是開始", "唯一只有他", "姜太公", "姜先生",
            "李云", "白云機場", "頭髮", "源頭發現", "歌手表演", "選手表現", "控制作業", "抑制作用", "限制造成", "若干燥熱的日子", "枝干擾",
            "山谷倉庫", "大象征服", "上面包著布", "畫面條件", "放松鼠回去", "批准備案", "中上游客運", "若干活動", "丰采", "水果汁", "系統",
            "斗篷", "北斗牛", "茶葉", "制度", "一出戲", "面具", "表面", "千里", "里程",
            "白后", "人數只算一次", "收合並顯示", "開頭發佈",
        ] {
            XCTAssertEqual(TaiwanChinese.converted(text), text)
        }
        // One stray character does not get the correct ones around it changed.
        XCTAssertEqual(TaiwanChinese.converted("人們靠在欄杆旁边"), "人們靠在欄杆旁邊")
    }

    // MARK: - What is written

    func testIndoorAndOutdoorOnlyComeFromTheSetting() throws {
        let tags = (["室內", "海", "戶外"], ["indoor", "ocean", "outdoors"])
        for (setting, expected) in [("indoor", ["indoor"]), ("outdoor", ["outdoor"]), ("unclear", [])] {
            let result = try XCTUnwrap(ClipDescription(answer: answer(zh: tags.0, en: tags.1, setting: setting)))
            let written = result.assignments(catalog: TagCatalog.bundled)
            XCTAssertEqual(written.filter { $0.category == "place" }.map(\.value), expected, setting)
            XCTAssertFalse(written.contains { ["室內", "戶外", "indoors", "outdoors"].contains($0.value) })
            XCTAssertTrue(written.allSatisfy { $0.source == "ai" })
        }
        for id in ["indoor", "outdoor"] {
            XCTAssertTrue(TagCatalog.bundled.categories.contains { $0.id == "place" && $0.tags.contains { $0.id == id } }, id)
        }
    }

    func testCatalogTagsAreUsedWhereTheNameIsTheSame() throws {
        let category = try XCTUnwrap(TagCatalog.bundled.categories.first { $0.id == "nature" })
        let tag = try XCTUnwrap(category.tags.first)
        let name = try XCTUnwrap(tag.names["zh-Hant"])
        let result = try XCTUnwrap(ClipDescription(answer: answer(zh: [name, "木屐"], en: ["whatever", "wooden clogs"])))
        let written = result.assignments(catalog: TagCatalog.bundled)
        XCTAssertTrue(written.contains(.ai(category: "nature", value: tag.id)))
        XCTAssertFalse(written.contains { $0.value == "whatever" })
        XCTAssertTrue(written.contains(.ai(category: "custom", value: "木屐")))
        XCTAssertTrue(written.contains(.ai(category: "custom", value: "wooden clogs")))
    }

    // MARK: - Search and MCP

    private func footage(_ description: AIDescription?, name: String = "a.jpg") -> Footage {
        var footage = Footage(
            id: UUID(), warehouseID: UUID(), relativePath: name, filename: name, size: 1, mtime: 1,
            status: .available, createdAt: Date(), updatedAt: Date(), userNotes: "", tags: []
        )
        footage.aiDescription = description
        return footage
    }

    func testSearchFindsDescriptions() {
        let described = footage(AIDescription(
            zh: "一個人在碼頭餵海鳥。", en: "A person feeds birds at an education center.", model: "qwen3-vl-4b-4bit",
            promptVersion: 1, createdAt: Date()
        ))
        let context = SearchService.Context(warehouseName: "", warehousePath: "", isOnline: true)
        func finds(_ query: String) -> Bool {
            !SearchService.rank(
                query: query, items: [(described, context), (footage(nil, name: "b.jpg"), context)],
                catalog: TagCatalog(categories: [])
            ).isEmpty
        }
        for query in ["碼頭", "餵海鳥", "bird", "birds", "Education"] { XCTAssertTrue(finds(query), query) }
        for query in ["cat", "火車", "duc"] { XCTAssertFalse(finds(query), query) }
    }

    /// Also with location sharing off: the model never gets the place.
    func testMCPReturnsTheDescriptionAndItsModel() throws {
        let item = footage(AIDescription(
            zh: "雪地裡的狗。", en: "A dog in the snow.", model: "qwen3-vl-2b-4bit", promptVersion: 1, createdAt: Date()
        ))
        let runtime = WarehouseRuntime(
            preference: WarehousePreference(id: item.warehouseID, name: "A", path: "/a"), isOnline: true,
            isReconciling: false, footage: [item], groups: []
        )
        for shareGPS in [true, false] {
            let snapshot = MCPSnapshot(
                enabled: true, shareGPS: shareGPS, warehouses: [runtime], catalog: TagCatalog(categories: []), glossary: .empty
            )
            func call(_ tool: String, _ arguments: [String: Any]) throws -> [[String: Any]] {
                let text = MCPTools.call(tool, arguments: arguments, snapshot: snapshot).content.first?["text"] as? String ?? ""
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], text)
                return try XCTUnwrap(object["items"] as? [[String: Any]], text)
            }
            let details = try call("get_media", ["ids": [item.id.uuidString]])
            XCTAssertEqual(details.first?["ai_description"] as? [String: String], [
                "zh": "雪地裡的狗。", "en": "A dog in the snow.", "model": "qwen3-vl-2b-4bit",
            ])
            XCTAssertEqual(try call("search_media", ["query": "snow"]).count, 1)
        }
    }

    /// The model may leave the English sentence out: then there is none, not an empty one.
    func testDescriptionWithoutEnglish() throws {
        let description = AIDescription(zh: "雪地裡的狗。", en: "", model: "qwen3-vl-4b-4bit", promptVersion: 2, createdAt: Date())
        XCTAssertEqual(description.text(locale: "en"), "雪地裡的狗。")
        let item = footage(description)
        let context = SearchService.Context(warehouseName: "", warehousePath: "", isOnline: true)
        func found(_ query: String) -> Int {
            SearchService.rank(query: query, items: [(item, context)], catalog: TagCatalog(categories: [])).count
        }
        XCTAssertEqual(found("雪地"), 1)
        for query in ["snow", "s", "en"] { XCTAssertEqual(found(query), 0, query) }
        let runtime = WarehouseRuntime(
            preference: WarehousePreference(id: item.warehouseID, name: "A", path: "/a"), isOnline: true,
            isReconciling: false, footage: [item], groups: []
        )
        let snapshot = MCPSnapshot(
            enabled: true, shareGPS: false, warehouses: [runtime], catalog: TagCatalog(categories: []), glossary: .empty
        )
        let text = MCPTools.call("get_media", arguments: ["ids": [item.id.uuidString]], snapshot: snapshot).content.first?["text"] as? String
        let object = try JSONSerialization.jsonObject(with: Data(XCTUnwrap(text).utf8)) as? [String: Any]
        XCTAssertEqual((object?["items"] as? [[String: Any]])?.first?["ai_description"] as? [String: String], [
            "zh": "雪地裡的狗。", "model": "qwen3-vl-4b-4bit",
        ])
    }

    func testOlderResultsStayCurrent() {
        for (version, model, isCurrent) in [
            (1, "qwen3-vl-4b-4bit", true), (1, "qwen3-vl-2b-4bit", true), (ClipPrompt.version, "qwen3-vl-4b-4bit", true),
            (0, "qwen3-vl-4b-4bit", false), (1, "apple_vision", false),
        ] {
            let description = AIDescription(zh: "海", en: "", model: model, promptVersion: version, createdAt: Date())
            XCTAssertEqual(description.isCurrent, isCurrent, "\(model) \(version)")
        }
    }

    func testDurationAndEstimate() {
        var speed = ClipSpeed()
        XCTAssertNil(speed.estimate(photos: 1, videos: 0))
        speed.add(seconds: 10, isVideo: false)
        XCTAssertEqual(speed.estimate(photos: 3, videos: 0) ?? 0, 30, accuracy: 0.01)
        XCTAssertNotNil(speed.estimate(photos: 0, videos: 2), "a video is guessed from photos until one is measured")
        XCTAssertTrue(ClipTaggingCopy.duration(61).contains("2"))
    }
}

/// The pictures handed to the model.
final class ClipImagesTests: XCTestCase {
    private var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("rolltag-frames-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: temp) }

    private func picture(gray: CGFloat, width: Int = 1600, height: Int = 800) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
        ))
        context.setFillColor(CGColor(red: gray, green: gray, blue: gray, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func brightness(_ image: CGImage) throws -> Int {
        var pixel: [UInt8] = [0, 0, 0, 0]
        let context = try XCTUnwrap(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Int(pixel[0])
    }

    func testPhotoIsOnePictureOf512() async throws {
        let url = temp.appendingPathComponent("a.png")
        let target = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(target, try picture(gray: 0.5), nil)
        XCTAssertTrue(CGImageDestinationFinalize(target))
        let images = await FrameExtractor.clipImages(url: url)
        XCTAssertEqual(images.map { [$0.width, $0.height] }, [[512, 256]])
        // The other engines still get the larger one.
        let stills = await FrameExtractor.jpegStills(url: url)
        let still = try XCTUnwrap(stills.first)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(still as CFData, nil))
        XCTAssertEqual(CGImageSourceCreateImageAtIndex(source, 0, nil)?.width, 768)
    }

    /// Three moments, in order, also when the whole video has a single key frame.
    func testVideoIsThreeFramesInOrder() async throws {
        let url = temp.appendingPathComponent("a.mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 1600, AVVideoHeightKey: 800,
            AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: 1000],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: 1600, kCVPixelBufferHeightKey as String: 800,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for index in 0..<40 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            memset(CVPixelBufferGetBaseAddress(pixels), Int32(index * 6), CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 10)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)

        let images = await FrameExtractor.clipImages(url: url)
        XCTAssertEqual(images.count, 3)
        for image in images {
            XCTAssertEqual(image.width, 512)
            XCTAssertEqual(image.height, 256, accuracy: 1)
        }
        let levels = try images.map(brightness)
        // 15, 50 and 85 % of 40 frames that get lighter by 6 each.
        for (level, expected) in zip(levels, [36, 120, 204]) { XCTAssertEqual(level, expected, accuracy: 30, "\(levels)") }
    }
}
