import Foundation

struct PreferenceFile: Codable, Equatable {
    var version: Int
    var warehouses: [WarehousePreference]
    var ai: AIPreference
    var shortcuts: ShortcutPreference
    var glossary: KeywordGlossary
    var recentCustomTags: [String]
    var invertTwoFingerPan: Bool
    var primaryDisplayID: UInt32?
    var fontSizeStep: Int
    /// Audio waveform above the player's scrub bar. Default on; only `false` is written to config.json.
    var showsAudioWaveform: Bool
    /// Settings → AI 連線 (MCP). Everything off by default; only written once something is turned on.
    var mcp: MCPPreference = .empty

    static let currentVersion = 1

    enum CodingKeys: String, CodingKey {
        case version
        case warehouses
        case ai
        case shortcuts
        case glossary
        case recentCustomTags
        case invertTwoFingerPan
        case primaryDisplayID
        case fontSizeStep
        case showsAudioWaveform
        case mcp
    }

    static var empty: PreferenceFile {
        PreferenceFile(version: currentVersion, warehouses: [], ai: .empty, shortcuts: .empty, glossary: .empty, invertTwoFingerPan: false, primaryDisplayID: nil, fontSizeStep: AppFontSize.defaultStep)
    }

    init(
        version: Int,
        warehouses: [WarehousePreference],
        ai: AIPreference = .empty,
        shortcuts: ShortcutPreference = .empty,
        glossary: KeywordGlossary = .empty,
        recentCustomTags: [String] = [],
        invertTwoFingerPan: Bool = false,
        primaryDisplayID: UInt32? = nil,
        fontSizeStep: Int = AppFontSize.defaultStep,
        showsAudioWaveform: Bool = true
    ) {
        self.version = version
        self.warehouses = warehouses
        self.ai = ai
        self.shortcuts = shortcuts
        self.glossary = glossary
        self.recentCustomTags = recentCustomTags
        self.invertTwoFingerPan = invertTwoFingerPan
        self.primaryDisplayID = primaryDisplayID
        self.fontSizeStep = AppFontSize.clamped(fontSizeStep)
        self.showsAudioWaveform = showsAudioWaveform
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? PreferenceFile.currentVersion
        warehouses = try container.decodeIfPresent([WarehousePreference].self, forKey: .warehouses) ?? []
        if let decodedAI = try container.decodeIfPresent(AIPreference.self, forKey: .ai) {
            ai = decodedAI
        } else if let flatAI = try? AIPreference(from: decoder) {
            ai = flatAI
        } else {
            ai = .empty
        }
        shortcuts = try container.decodeIfPresent(ShortcutPreference.self, forKey: .shortcuts) ?? .empty
        glossary = try container.decodeIfPresent(KeywordGlossary.self, forKey: .glossary) ?? .empty
        recentCustomTags = try container.decodeIfPresent([String].self, forKey: .recentCustomTags) ?? []
        invertTwoFingerPan = try container.decodeIfPresent(Bool.self, forKey: .invertTwoFingerPan) ?? false
        if let storedID = try container.decodeIfPresent(UInt32.self, forKey: .primaryDisplayID), storedID != 0 {
            primaryDisplayID = storedID
        } else {
            primaryDisplayID = nil
        }
        fontSizeStep = AppFontSize.clamped(
            try container.decodeIfPresent(Int.self, forKey: .fontSizeStep) ?? AppFontSize.defaultStep
        )
        showsAudioWaveform = try container.decodeIfPresent(Bool.self, forKey: .showsAudioWaveform) ?? true
        // A value this version cannot read means nothing is shared, and must not make the whole file unreadable.
        mcp = (try? container.decodeIfPresent(MCPPreference.self, forKey: .mcp)).flatMap { $0 } ?? .empty
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(warehouses, forKey: .warehouses)
        try container.encode(ai, forKey: .ai)
        if shortcuts != .empty {
            try container.encode(shortcuts, forKey: .shortcuts)
        }
        if glossary != .empty {
            try container.encode(glossary, forKey: .glossary)
        }
        if !recentCustomTags.isEmpty {
            try container.encode(recentCustomTags, forKey: .recentCustomTags)
        }
        if invertTwoFingerPan {
            try container.encode(invertTwoFingerPan, forKey: .invertTwoFingerPan)
        }
        if let primaryDisplayID {
            try container.encode(primaryDisplayID, forKey: .primaryDisplayID)
        }
        let step = AppFontSize.clamped(fontSizeStep)
        if step != AppFontSize.defaultStep {
            try container.encode(step, forKey: .fontSizeStep)
        }
        if !showsAudioWaveform {
            try container.encode(showsAudioWaveform, forKey: .showsAudioWaveform)
        }
        if mcp != .empty {
            try container.encode(mcp, forKey: .mcp)
        }
    }
}

/// What AI apps may read through the MCP server. Every switch defaults to off.
struct MCPPreference: Codable, Equatable {
    var enabled: Bool
    var allowedWarehouseIDs: Set<UUID>
    var shareGPS: Bool

    static let empty = MCPPreference(enabled: false, allowedWarehouseIDs: [], shareGPS: false)

    init(enabled: Bool, allowedWarehouseIDs: Set<UUID>, shareGPS: Bool) {
        self.enabled = enabled
        self.allowedWarehouseIDs = allowedWarehouseIDs
        self.shareGPS = shareGPS
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        allowedWarehouseIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .allowedWarehouseIDs) ?? []
        shareGPS = try container.decodeIfPresent(Bool.self, forKey: .shareGPS) ?? false
    }
}

enum LocalAIScheme: String, CaseIterable, Identifiable, Codable {
    case qwen4B = "qwen3_vl_4b"
    case qwen2B = "qwen3_vl_2b"
    case appleVision = "apple_vision"
    // Never ran their own model. Only here so that files already downloaded can be seen, moved and deleted.
    case florence2Base = "florence2_base"
    case ramPlus = "ram_plus"

    static let standard = LocalAIScheme.qwen4B

    /// What can be chosen in Settings.
    static let allCases: [LocalAIScheme] = [.qwen4B, .qwen2B, .appleVision]
    static let retired: [LocalAIScheme] = [.florence2Base, .ramPlus]

    var id: String { rawValue }

    /// Qwen3-VL: 4B and 2B are one engine and only differ in the model folder.
    var isQwen: Bool { self == .qwen4B || self == .qwen2B }

    var provider: AIProvider {
        switch self {
        case .qwen4B, .florence2Base, .ramPlus: return .qwen4B
        case .qwen2B: return .qwen2B
        case .appleVision: return .appleVision
        }
    }

    /// The name recorded with each result.
    var defaultModel: String {
        switch self {
        case .qwen4B: return "qwen3-vl-4b-4bit"
        case .qwen2B: return "qwen3-vl-2b-4bit"
        case .appleVision, .florence2Base, .ramPlus: return rawValue
        }
    }

    static func title(forModel model: String) -> String {
        allCases.first { $0.defaultModel == model }?.title ?? model
    }

    var title: String {
        switch self {
        case .qwen4B: return "Qwen3-VL 4B"
        case .qwen2B: return "Qwen3-VL 2B"
        case .appleVision: return "Apple Vision"
        case .florence2Base: return "MS Florence-2 Base"
        case .ramPlus: return "RAM++"
        }
    }

    var detail: String {
        switch self {
        case .qwen4B:
            return String(localized: "settings.ai.local.scheme.qwen3_vl_4b.desc")
        case .qwen2B:
            return String(localized: "settings.ai.local.scheme.qwen3_vl_2b.desc")
        case .appleVision:
            return String(localized: "settings.ai.local.scheme.apple_vision.desc")
        case .florence2Base, .ramPlus:
            return String(localized: "settings.ai.local.scheme.retired.desc")
        }
    }
}

enum AIProvider: String, CaseIterable, Identifiable, Codable, Hashable {
    case qwen4B = "qwen3_vl_4b"
    case qwen2B = "qwen3_vl_2b"
    case appleVision = "apple_vision"
    case gemini
    case openai
    case twelvelabs
    case dashscope
    case anthropic

    var id: String { rawValue }

    var isLocal: Bool {
        self == .appleVision || self == .qwen4B || self == .qwen2B
    }

    var localizationKey: String { "ai.provider.\(rawValue)" }
    var capabilityKey: String { "ai.capability.\(rawValue)" }

    var usageURL: URL? {
        switch self {
        case .gemini:
            URL(string: "https://aistudio.google.com/usage")
        case .openai:
            URL(string: "https://platform.openai.com/usage")
        default:
            nil
        }
    }

    var infoURL: URL? { nil }

    static let taggingPriority: [AIProvider] = [.gemini, .openai]

    static var cloudProviders: [AIProvider] { [.gemini, .openai] }

    static var keyedProviders: [AIProvider] { allCases.filter(\.needsAPIKey) }

    var needsAPIKey: Bool { !isLocal }

    var supportsFrameTagging: Bool {
        isLocal || self == .gemini || self == .openai
    }

    var selectableModels: [String] {
        switch self {
        case .gemini:
            ["gemini-3.5-flash-lite", "gemini-3.1-flash-lite", "gemini-3.5-flash", "gemini-3.8-flash"]
        case .openai:
            ["gpt-4.1-mini", "gpt-4.1", "gpt-4o"]
        case .appleVision:
            ["apple_vision"]
        case .qwen4B:
            [LocalAIScheme.qwen4B.defaultModel]
        case .qwen2B:
            [LocalAIScheme.qwen2B.defaultModel]
        case .twelvelabs:
            ["pegasus-1.2"]
        case .dashscope:
            ["qwen-vl-max", "qwen-vl-plus"]
        case .anthropic:
            ["claude-sonnet-4-5", "claude-sonnet-4", "claude-opus-4"]
        }
    }

    var defaultModel: String { selectableModels.first ?? "" }

    var retiredModelReplacements: [String: String] {
        switch self {
        case .gemini:
            [
                "gemini-2.5-flash-lite": "gemini-3.5-flash-lite",
                "gemini-2.0-flash-lite": "gemini-3.5-flash-lite",
                "gemini-2.0-flash": "gemini-3.5-flash",
                "gemini-2.5-flash": "gemini-3.5-flash",
                "gemini-2.5-pro": "gemini-3.8-flash",
            ]
        default:
            [:]
        }
    }

    func canonicalModel(_ stored: String) -> String {
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmed.isEmpty ? defaultModel : trimmed
        return retiredModelReplacements[candidate] ?? candidate
    }

    func pickerModels(stored: String) -> [String] {
        let resolved = canonicalModel(stored)
        guard !selectableModels.contains(resolved) else {
            return selectableModels
        }
        return selectableModels + [resolved]
    }
}

struct AITaggingRoute: Equatable {
    var provider: AIProvider
    var apiKey: String
    var model: String
}

/// Seconds one photo and one video took, averaged over recent clips.
struct ClipSpeed: Codable, Equatable {
    var photo: Double?
    var video: Double?

    mutating func add(seconds: Double, isVideo: Bool) {
        // Recent clips count more, so a changed Mac or model shows up after a few of them.
        func blended(_ old: Double?) -> Double { old.map { $0 * 0.8 + seconds * 0.2 } ?? seconds }
        if isVideo { video = blended(video) } else { photo = blended(photo) }
    }

    /// Nil until something has been measured. One kind stands in for the other: a video (three pictures) takes about
    /// one and a half times as long as a photo.
    func estimate(photos: Int, videos: Int) -> Double? {
        guard let onePhoto = photo ?? video.map({ $0 / 1.5 }), let oneVideo = video ?? photo.map({ $0 * 1.5 }) else {
            return nil
        }
        return Double(photos) * onePhoto + Double(videos) * oneVideo
    }
}

struct AIProviderSettings: Codable, Equatable {
    var apiKey: String
    var model: String
}

struct AIPreference: Codable, Equatable {
    var localAIEnabled: Bool
    var localAIScheme: LocalAIScheme
    var activeCloudPlatform: AIProvider?
    var geminiApiKey: String
    var geminiModel: String
    var openaiApiKey: String
    var openaiModel: String
    var skipImplausibleCaptureDates: Bool
    var examples: [AITaggingExample]
    /// Where local models are kept. Nil (not written) means `~/rolltag/models`.
    var modelsFolder: String?
    /// How fast this Mac was the last time it described clips, by model name and prompt version: another prompt or
    /// picture size has another speed. For the estimate before a run.
    private(set) var clipSpeeds: [String: ClipSpeed] = [:]

    func clipSpeed(of model: String) -> ClipSpeed? { clipSpeeds["\(model)#\(ClipPrompt.version)"] }

    /// Also drops what was measured with earlier versions.
    mutating func setClipSpeed(_ speed: ClipSpeed, of model: String) {
        clipSpeeds = clipSpeeds.filter { $0.key != model && !$0.key.hasPrefix(model + "#") }
        clipSpeeds["\(model)#\(ClipPrompt.version)"] = speed
    }

    enum CodingKeys: String, CodingKey {
        case localAIEnabled
        /// Only written, never read: older versions cannot read a config whose value they do not know, so they always
        /// find `apple_vision` here. `localAIModel` has the real choice.
        case localAIScheme
        case localAIModel
        case activeCloudPlatform
        case geminiApiKey
        case geminiModel
        case openaiApiKey
        case openaiModel
        case skipImplausibleCaptureDates
        case examples
        case modelsFolder
        case clipSpeeds

        // Legacy compatibility keys
        case useJoyTag
        case selectedProvider
        case providers
    }

    static var empty: AIPreference {
        AIPreference(
            localAIEnabled: true,
            localAIScheme: .standard,
            activeCloudPlatform: .gemini,
            geminiApiKey: "",
            geminiModel: "gemini-3.5-flash-lite",
            openaiApiKey: "",
            openaiModel: "gpt-4.1-mini",
            skipImplausibleCaptureDates: true,
            examples: []
        )
    }

    init(
        localAIEnabled: Bool = true,
        localAIScheme: LocalAIScheme = .standard,
        activeCloudPlatform: AIProvider? = .gemini,
        geminiApiKey: String = "",
        geminiModel: String = "gemini-3.5-flash-lite",
        openaiApiKey: String = "",
        openaiModel: String = "gpt-4.1-mini",
        skipImplausibleCaptureDates: Bool = true,
        examples: [AITaggingExample] = [],
        modelsFolder: String? = nil
    ) {
        self.localAIEnabled = localAIEnabled
        self.localAIScheme = localAIScheme
        self.activeCloudPlatform = activeCloudPlatform
        self.geminiApiKey = geminiApiKey
        self.geminiModel = geminiModel.isEmpty ? "gemini-3.5-flash-lite" : geminiModel
        self.openaiApiKey = openaiApiKey
        self.openaiModel = openaiModel.isEmpty ? "gpt-4.1-mini" : openaiModel
        self.skipImplausibleCaptureDates = skipImplausibleCaptureDates
        self.examples = examples
        self.modelsFolder = modelsFolder
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        let legacySelectedRaw = try container.decodeIfPresent(String.self, forKey: .selectedProvider)

        if let enabled = try container.decodeIfPresent(Bool.self, forKey: .localAIEnabled) {
            localAIEnabled = enabled
        } else if let joyTag = try container.decodeIfPresent(Bool.self, forKey: .useJoyTag) {
            localAIEnabled = joyTag
        } else if legacySelectedRaw == "joytag" {
            localAIEnabled = true
        } else {
            localAIEnabled = true
        }

        // `localAIScheme` alone is from a version that wrote `apple_vision` without being asked, or had models that are
        // gone. That, and anything this version does not know, becomes the standard model.
        func stored(_ key: CodingKeys) -> String? {
            (try? container.decodeIfPresent(String.self, forKey: key)).flatMap { $0 }
        }
        let scheme = stored(.localAIModel).flatMap(LocalAIScheme.init(rawValue:))
        localAIScheme = scheme.flatMap { LocalAIScheme.allCases.contains($0) ? $0 : nil } ?? .standard

        if container.contains(.activeCloudPlatform), (try? container.decodeNil(forKey: .activeCloudPlatform)) != true {
            // A service this version does not know: none, rather than sending pictures to another one.
            let active = stored(.activeCloudPlatform).flatMap(AIProvider.init(rawValue:))
            activeCloudPlatform = active?.isLocal == true ? nil : active
        } else if let legacySelectedRaw {
            if legacySelectedRaw == "joytag" {
                activeCloudPlatform = nil
            } else if let selected = AIProvider(rawValue: legacySelectedRaw) {
                activeCloudPlatform = selected.isLocal ? nil : selected
            } else {
                activeCloudPlatform = nil
            }
        } else {
            activeCloudPlatform = .gemini
        }

        let legacyProviders = try container.decodeIfPresent([AIProvider: AIProviderSettings].self, forKey: .providers) ?? [:]

        let gKey = try container.decodeIfPresent(String.self, forKey: .geminiApiKey)
            ?? legacyProviders[.gemini]?.apiKey ?? ""
        let gModel = try container.decodeIfPresent(String.self, forKey: .geminiModel)
            ?? legacyProviders[.gemini]?.model ?? "gemini-3.5-flash-lite"
        geminiApiKey = gKey
        geminiModel = gModel.isEmpty ? "gemini-3.5-flash-lite" : gModel

        let oKey = try container.decodeIfPresent(String.self, forKey: .openaiApiKey)
            ?? legacyProviders[.openai]?.apiKey ?? ""
        let oModel = try container.decodeIfPresent(String.self, forKey: .openaiModel)
            ?? legacyProviders[.openai]?.model ?? "gpt-4.1-mini"
        openaiApiKey = oKey
        openaiModel = oModel.isEmpty ? "gpt-4.1-mini" : oModel

        skipImplausibleCaptureDates = try container.decodeIfPresent(Bool.self, forKey: .skipImplausibleCaptureDates) ?? true
        examples = try container.decodeIfPresent([AITaggingExample].self, forKey: .examples) ?? []
        // A value this version cannot read means the default folder, and must not make the whole file unreadable.
        let folder = (try? container.decodeIfPresent(String.self, forKey: .modelsFolder)).flatMap { $0 }
        modelsFolder = folder?.isEmpty == true ? nil : folder
        clipSpeeds = (try? container.decodeIfPresent([String: ClipSpeed].self, forKey: .clipSpeeds)).flatMap { $0 } ?? [:]
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(localAIEnabled, forKey: .localAIEnabled)
        try container.encode(LocalAIScheme.appleVision, forKey: .localAIScheme)
        try container.encode(localAIScheme, forKey: .localAIModel)
        if let activeCloudPlatform {
            try container.encode(activeCloudPlatform, forKey: .activeCloudPlatform)
        }
        if !geminiApiKey.isEmpty {
            try container.encode(geminiApiKey, forKey: .geminiApiKey)
        }
        try container.encode(geminiModel, forKey: .geminiModel)
        if !openaiApiKey.isEmpty {
            try container.encode(openaiApiKey, forKey: .openaiApiKey)
        }
        try container.encode(openaiModel, forKey: .openaiModel)
        try container.encode(skipImplausibleCaptureDates, forKey: .skipImplausibleCaptureDates)
        if !examples.isEmpty {
            try container.encode(examples, forKey: .examples)
        }
        try container.encodeIfPresent(modelsFolder, forKey: .modelsFolder)
        if !clipSpeeds.isEmpty {
            try container.encode(clipSpeeds, forKey: .clipSpeeds)
        }
    }

    // Legacy compatibility properties
    var selectedProvider: AIProvider? {
        get { activeCloudPlatform }
        set { activeCloudPlatform = newValue?.isLocal == true ? nil : newValue }
    }

    var useJoyTag: Bool {
        get { localAIEnabled }
        set { localAIEnabled = newValue }
    }

    var providers: [AIProvider: AIProviderSettings] {
        get {
            var result: [AIProvider: AIProviderSettings] = [:]
            if !geminiApiKey.isEmpty || !geminiModel.isEmpty {
                result[.gemini] = AIProviderSettings(apiKey: geminiApiKey, model: geminiModel)
            }
            if !openaiApiKey.isEmpty || !openaiModel.isEmpty {
                result[.openai] = AIProviderSettings(apiKey: openaiApiKey, model: openaiModel)
            }
            return result
        }
        set {
            if let gemini = newValue[.gemini] {
                geminiApiKey = gemini.apiKey
                geminiModel = gemini.model
            }
            if let openai = newValue[.openai] {
                openaiApiKey = openai.apiKey
                openaiModel = openai.model
            }
        }
    }

    func settings(for provider: AIProvider) -> AIProviderSettings {
        switch provider {
        case .gemini:
            return AIProviderSettings(apiKey: geminiApiKey, model: geminiModel)
        case .openai:
            return AIProviderSettings(apiKey: openaiApiKey, model: openaiModel)
        default:
            return AIProviderSettings(apiKey: "", model: provider.defaultModel)
        }
    }

    func hasKey(for provider: AIProvider) -> Bool {
        switch provider {
        case .gemini:
            return !geminiApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .openai:
            return !openaiApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default:
            return provider.isLocal
        }
    }

    func apiKey(for provider: AIProvider) -> String {
        switch provider {
        case .gemini:
            return geminiApiKey
        case .openai:
            return openaiApiKey
        default:
            return ""
        }
    }

    func displayedModel(for provider: AIProvider) -> String {
        switch provider {
        case .gemini:
            return provider.canonicalModel(geminiModel)
        case .openai:
            return provider.canonicalModel(openaiModel)
        default:
            return provider.defaultModel
        }
    }

    func resolvedModel(for provider: AIProvider) -> String {
        displayedModel(for: provider)
    }

    func taggingRoute() -> AITaggingRoute? {
        taggingRoutes().first
    }

    func cloudTaggingRoutes() -> [AITaggingRoute] {
        var routes: [AITaggingRoute] = []
        var cloudOrder = AIProvider.taggingPriority
        if let active = activeCloudPlatform, active.needsAPIKey {
            cloudOrder = [active] + cloudOrder.filter { $0 != active }
        }
        for provider in cloudOrder where hasKey(for: provider) {
            routes.append(
                AITaggingRoute(
                    provider: provider,
                    apiKey: apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines),
                    model: resolvedModel(for: provider)
                )
            )
        }
        return routes
    }

    func taggingRoutes(overrideLocalScheme: LocalAIScheme? = nil, skipLocalAI: Bool = false) -> [AITaggingRoute] {
        var routes: [AITaggingRoute] = []
        if !skipLocalAI && localAIEnabled {
            let scheme = overrideLocalScheme ?? localAIScheme
            routes.append(
                AITaggingRoute(
                    provider: scheme.provider,
                    apiKey: "",
                    model: scheme.defaultModel
                )
            )
        }
        routes.append(contentsOf: cloudTaggingRoutes())
        return routes
    }
}

struct WarehousePreference: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var path: String
    var bookmark: Data?

    var url: URL {
        URL(fileURLWithPath: path)
    }
}

enum SmartCollection: String, CaseIterable, Identifiable {
    case all
    case tagged
    case untagged
    case missing
    case duplicates
    case retouch

    var id: String { rawValue }

    var localizationKey: String {
        "collection.\(rawValue)"
    }
}

enum SidebarSelection: Hashable {
    case collection(SmartCollection)
    case warehouse(UUID)
    /// Relative folder inside a warehouse. Search and the grid stay inside this folder and its descendants.
    case warehouseFolder(UUID, String)
    /// Imported GPX filename inside a warehouse. Grid shows files whose folder is assigned to this track and whose time falls in the span.
    case gpx(UUID, String)
    /// Saved itinerary inside a warehouse. Grid shows member clips; the player pane is a map.
    case itinerary(UUID, UUID)
    case tagCategory(String)
}

struct FolderRef: Hashable, Identifiable, Sendable {
    var warehouseID: UUID
    var relativePath: String

    var id: String { "\(warehouseID.uuidString)/\(relativePath)" }

    var folderName: String {
        (relativePath as NSString).lastPathComponent
    }
}
