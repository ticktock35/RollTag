import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

struct WarehouseRuntime: Identifiable, Hashable {
    var preference: WarehousePreference
    var isOnline: Bool
    var isReconciling: Bool
    var footage: [Footage]
    var groups: [DuplicateGroup]
    var gpx: WarehouseGPXState
    var itineraries: [ItineraryRecord]
    var declinedRetouchIDs: Set<UUID>
    var footageByID: [UUID: Footage]
    var folderNodes: [WarehouseFolderNode]

    var id: UUID { preference.id }

    init(
        preference: WarehousePreference,
        isOnline: Bool,
        isReconciling: Bool,
        footage: [Footage],
        groups: [DuplicateGroup],
        gpx: WarehouseGPXState = .empty,
        itineraries: [ItineraryRecord] = [],
        declinedRetouchIDs: Set<UUID> = []
    ) {
        self.preference = preference
        self.isOnline = isOnline
        self.isReconciling = isReconciling
        self.footage = footage
        self.groups = groups
        self.gpx = gpx
        self.itineraries = itineraries
        self.declinedRetouchIDs = declinedRetouchIDs
        self.footageByID = Dictionary(uniqueKeysWithValues: footage.map { ($0.id, $0) })
        self.folderNodes = WarehouseFolderTree.nodes(warehouseID: preference.id, from: footage)
    }

    func updating(
        isOnline: Bool? = nil,
        isReconciling: Bool? = nil,
        footage: [Footage]? = nil,
        groups: [DuplicateGroup]? = nil,
        gpx: WarehouseGPXState? = nil,
        itineraries: [ItineraryRecord]? = nil,
        declinedRetouchIDs: Set<UUID>? = nil
    ) -> WarehouseRuntime {
        WarehouseRuntime(
            preference: preference,
            isOnline: isOnline ?? self.isOnline,
            isReconciling: isReconciling ?? self.isReconciling,
            footage: footage ?? self.footage,
            groups: groups ?? self.groups,
            gpx: gpx ?? self.gpx,
            itineraries: itineraries ?? self.itineraries,
            declinedRetouchIDs: declinedRetouchIDs ?? self.declinedRetouchIDs
        )
    }
}

struct DuplicateKeepRequest: Equatable {
    var warehouseID: UUID
    var group: DuplicateGroup
    var keeperID: UUID
    var keeperName: String
    var otherCount: Int
}

/// A change of the models folder that is possible but not made yet.
struct LocalModelsChange: Equatable {
    /// What goes into config.json. Nil is the default folder.
    var customPath: String?
    /// Resolved folders.
    var from: String
    var to: String
    /// Known models in the old place, and the size of their files.
    var models: [LocalModelSpec]
    var bytes: Int64
}

struct LocalModelsNotice: Equatable {
    var text: String
    var isError: Bool
}

/// Why the models folder cannot change right now.
enum LocalModelsBlock: Equatable {
    case downloading
    case moving
    case tagging

    var message: String {
        switch self {
        case .downloading: return String(localized: "models.block.downloading")
        case .moving: return String(localized: "models.block.moving")
        case .tagging: return String(localized: "models.block.tagging")
        }
    }
}

struct MissingLocalModelPrompt: Identifiable, Equatable {
    var id: String { scheme.rawValue }
    let scheme: LocalAIScheme
    let targetIDs: [UUID]
    let requireConfirmation: Bool
}

@MainActor
@Observable
final class AppModel {
    var preference = PreferenceFile.empty
    var warehouses: [WarehouseRuntime] = []
    var sidebarSelection: SidebarSelection = .collection(.all) {
        didSet {
            // 倉庫沒接上的行程不打開：地圖縮圖要從倉庫讀，離開時也會寫鏡頭位置。
            if case .itinerary(let warehouseID, _) = sidebarSelection, sidebarSelection != oldValue,
               !ItineraryOfflinePolicy.canOpen(warehouseOnline: isWarehouseOnline(warehouseID)) {
                sidebarSelection = oldValue
                explainOfflineItinerary(warehouseID: warehouseID)
                return
            }
            if case .itinerary(let warehouseID, let itineraryID) = oldValue, sidebarSelection != oldValue {
                persistItineraryMapRegion(warehouseID: warehouseID, itineraryID: itineraryID)
            }
            itineraryGapPreview = nil
            if isShowingItineraryMap {
                presentFocusedMedia()
            } else {
                isPinningItineraryLocation = false
                // ⌘T 後播放在媒體庫那台；全螢幕中離開行程，先退出全螢幕再換回來，畫面才不會被拆在兩個視窗。
                if dualScreenItineraryMapOnPrimary, playback.isFullscreen {
                    playback.exitFullscreen()
                }
                dualScreenItineraryMapOnPrimary = false
            }
            syncWorkFolders(from: sidebarSelection)
            rebuildVisibleResults()
            refreshItineraryMapSnapshot()
        }
    }
    var workFolders: Set<FolderRef> = [] {
        didSet { rebuildVisibleResults() }
    }
    var searchText = "" {
        didSet { rebuildVisibleResults() }
    }
    var librarySort: LibrarySort = .capturedAt {
        didSet { rebuildVisibleResults() }
    }
    var sortAscending = true {
        didSet { rebuildVisibleResults() }
    }
    private(set) var visibleResults: [ScoredFootage] = []
    private(set) var scopedDuplicateGroups: [ResolvedDuplicateGroup] = []
    private(set) var scopedRetouchPairs: [RetouchCandidate] = []
    private(set) var sidebarCounts = SmartCollectionCounts()
    var libraryEpoch = 0
    var thumbRefreshToken = 0
    var selectedIDs: Set<UUID> = []
    var libraryGridFocused = false
    var gridColumnCount = 1
    private var lastGridWidth: CGFloat = 0
    private var selectionAnchorID: UUID?
    var expandedTagCategory: String?
    var statusMessage = ""
    var isBusy = false
    var showDuplicates = false
    var showShortcuts = false
    var showHelp = false
    var showSettings = false
    var isDualScreen = false
    /// 雙螢幕看行程時，⌘T 把地圖放到主要顯示器、播放區放到清單那一台。
    var dualScreenItineraryMapOnPrimary = false
    var openPlayerStage = false
    var attachedDisplays: [DisplayLayout.Screen] = []
    private var savedLibraryFrame: NSRect?
    private var screenObserver: NSObjectProtocol?
    private var exitingDualScreen = false
    var scanProgress: ScanProgress?
    var focusedFootageID: UUID?
    var trimSession: TrimSession?
    /// 0…1 while a trim export is writing. Nil when idle.
    var trimExportFraction: Double?
    var duplicatesKeyboardActive = 0
    var duplicateSelectedGroupID: UUID?
    var duplicatePendingDelete: DuplicateKeepRequest?
    var pendingMissingDeleteIDs: Set<UUID>? {
        didSet {
            // 確認框收起來時標題還在淡出，筆數留著上一次的，不會閃成 0。
            if let pendingMissingDeleteIDs { missingDeleteDialogCount = pendingMissingDeleteIDs.count }
        }
    }
    private(set) var missingDeleteDialogCount = 0
    var pendingAIConfirmation = false
    var localAIDownloadProgress: [LocalAIScheme: Double] = [:]
    var localAIDownloadError: [LocalAIScheme: String] = [:]
    /// Models folder and what is in it, as last looked at. Refreshed when disks come and go.
    private(set) var localAIModels: LocalAIModelsStatus
    /// Waiting for 搬過去 / 只改位置 / 取消.
    var pendingModelsChange: LocalModelsChange?
    /// The models move under way, and how far it is (0…1).
    private(set) var activeModelsMove: LocalModelsChange?
    private(set) var modelsMoveProgress = 0.0
    /// Outcome of the last change of the models folder, shown under its row in Settings.
    private(set) var modelsFolderNotice: LocalModelsNotice?
    var missingLocalModelPrompt: MissingLocalModelPrompt?
    var folderTimeOffsetPrompt: FolderTimeOffsetPrompt?
    var itineraryRenamePrompt: ItineraryRenamePrompt?
    var pendingItineraryDelete: ItineraryDeletePrompt?
    var itineraryRenameDraft = ""
    var itineraryMapRegionDraft: FittedMapRegion? {
        didSet {
            if itineraryMapRegionDraft == nil { itineraryMapRegionDraftID = nil }
        }
    }
    /// 草稿是哪一趟行程的。
    @ObservationIgnored private var itineraryMapRegionDraftID: UUID?
    private var pendingAINovelTags: [UUID: [TagAssignment]] = [:]
    private var pendingAIBeforeKeys: [UUID: Set<String>] = [:]
    /// What the tagging pass that waits for confirmation wrote. Cancelling undoes it.
    private var pendingAIBatch: AIBatch?
    /// Waiting for 開始: which clips, how long it will take.
    var clipPlan: ClipTaggingPlan?
    /// The local model is going through clips.
    var clipRun: ClipTaggingRun?
    var clipSummary: ClipTaggingSummary?
    /// The clip being described right now, so stopping does not have to wait for it.
    @ObservationIgnored var clipTask: Task<ClipDescription, Error>?
    /// What 「復原這一批」 takes back: the newest batch in the connected warehouses.
    private(set) var latestAIBatch: AIBatch?
    var pendingBatchUndo: AIBatch?
    var aiStopRequested = false
    var capturingShortcut: ShortcutAction?
    var shortcutCaptureMessage = ""
    var isPinningItineraryLocation = false
    var itineraryGapPreview: ItineraryGapPreview?
    var itineraryMapFocusToken = UUID()
    var itineraryMapFocusRegion: FittedMapRegion?
    /// Warehouse whose eject is under way (spinner on its row).
    private(set) var ejectInProgressIDs: Set<UUID> = []
    /// Volume of each online warehouse, refreshed whenever online state changes. Drives the eject button.
    private(set) var warehouseVolumes: [UUID: WarehouseVolume] = [:]
    /// Warehouses the user ejected in RollTag (⏏), with the volume they were on. Memory only: a restart,
    /// 「重新連上」, or that volume mounting again brings them back. Nothing else does.
    private(set) var manuallyEjected: [UUID: ReleasedWarehouse] = [:]
    let playback = PreviewPlayback()
    let waveforms = AudioWaveformController()
    let mcp: MCPController

    let catalog: TagCatalog

    var localeID: String { TagCatalogLoader.localeID() }

    private let store: PreferenceStore
    private let aiTags = AITagClient()
    let placeLookup: PlaceNameLookup
    private let modelVolumes: LocalModelVolumes
    private let modelInstaller: LocalAIInstaller
    private let modelFreeSpace: @Sendable (String) -> Int64?
    let clipAnswer: ClipDescriber.Answer
    private var modelsMoveTask: Task<Void, Never>?
    /// Entered while a move writes files, so quitting can wait for it to clean up.
    private let modelsMoveFiles = DispatchGroup()
    private let volumeMonitor = VolumeMonitor()
    var databases: [UUID: WarehouseDatabase] = [:]
    /// Warehouses whose files RollTag is letting go of for an eject in progress. Treated as offline.
    private var ejectingWarehouseIDs: Set<UUID> = []
    /// Shown as offline for an eject, but scans may still be finishing: keep the database open until they stop.
    private var ejectHoldingFilesIDs: Set<UUID> = []
    /// Warehouses whose reconcile is running right now (WarehouseRuntime.isReconciling resets when offline).
    private var activeReconcileIDs: Set<UUID> = []
    /// Eject status (done, still scanning) that scans finishing in other warehouses must not wipe.
    private var stickyStatusMessage: String?
    /// Footage the running AI tagging pass works on. Empty when AI tagging is idle.
    var aiTaggingFootageIDs: Set<UUID> = []
    private let ejectAbortFlags = WarehouseAbortFlags()
    private var securityScopes: [UUID: URL] = [:]
    private var lastProgressPublish: TimeInterval = 0
    private var keyMonitor: Any?
    private var mouseMonitor: Any?
    /// 媒體庫視窗裡最後一下點在格線上（或程式把鍵盤交給格線）。`libraryGridFocused` 點地圖、資料欄後
    /// 還會留著（方向鍵靠它），⌘⌫ 刪紀錄要更嚴，所以另外記。
    private var libraryGridClickedLast = false
    private var fullscreenObserver: NSObjectProtocol?
    private var fullscreenEnterObserver: NSObjectProtocol?
    private var discardedFootageIDs: Set<UUID> = []
    private var reconcileRunning = false
    private var suppressVolumeReconcileUntil = Date.distantPast
    private var statusHintToken = UUID()
    private var lastInputSourceHintAt = Date.distantPast

    init(
        store: PreferenceStore = PreferenceStore(),
        catalog: TagCatalog = TagCatalogLoader.load(),
        mcp: MCPController? = nil,
        modelVolumes: LocalModelVolumes = .live,
        modelInstaller: LocalAIInstaller = .shared,
        modelFreeSpace: @escaping @Sendable (String) -> Int64? = { LocalModelsMover.freeSpace(at: $0) },
        clipAnswer: @escaping ClipDescriber.Answer = {
            try await QwenVisionEngine.shared.answer(prompt: $0, images: $1, model: $2)
        }
    ) {
        self.store = store
        self.catalog = catalog
        self.mcp = mcp ?? MCPController()
        self.placeLookup = PlaceNameLookup(homeDirectory: store.homeDirectory)
        self.modelVolumes = modelVolumes
        self.modelInstaller = modelInstaller
        self.modelFreeSpace = modelFreeSpace
        self.clipAnswer = clipAnswer
        self.localAIModels = LocalAIStore(home: store.modelsHome, volumes: modelVolumes).status()
    }

    // MARK: - MCP (read-only access for AI apps)

    /// What the MCP tools may see right now: allowed warehouses that are online and not ejected or being ejected.
    func mcpSnapshot() -> MCPSnapshot {
        let settings = preference.mcp
        guard settings.enabled else { return .disabled }
        let visible = warehouses.filter { warehouse in
            guard settings.allowedWarehouseIDs.contains(warehouse.id), warehouse.isOnline,
                  let item = preference.warehouses.first(where: { $0.id == warehouse.id }),
                  item.path == warehouse.preference.path
            else { return false }
            return isAvailable(item)
        }
        return MCPSnapshot(
            enabled: true,
            shareGPS: settings.shareGPS,
            warehouses: visible,
            catalog: catalog,
            glossary: preference.glossary,
            hiddenRoots: preference.warehouses
                .filter { item in !visible.contains { $0.id == item.id } }
                .map(\.path)
        )
    }

    func syncMCPServer() {
        mcp.sync(enabled: preference.mcp.enabled) { [weak self] in
            self?.mcpSnapshot() ?? .disabled
        }
    }

    func updateMCPEnabled(_ on: Bool) {
        preference.mcp.enabled = on
        persistPreference()
        syncMCPServer()
    }

    func updateMCPAllowed(_ allowed: Bool, warehouseID: UUID) {
        if allowed {
            preference.mcp.allowedWarehouseIDs.insert(warehouseID)
        } else {
            preference.mcp.allowedWarehouseIDs.remove(warehouseID)
        }
        persistPreference()
    }

    func updateMCPShareGPS(_ on: Bool) {
        preference.mcp.shareGPS = on
        persistPreference()
    }

    func selectLibrarySort(_ sort: LibrarySort) {
        if librarySort == sort {
            sortAscending.toggle()
        } else {
            librarySort = sort
            sortAscending = sort.defaultAscending
        }
    }

    var selectedFootage: [Footage] {
        selectedIDs.compactMap { footage(id: $0) }
    }

    var focusedFootage: Footage? {
        if let focusedFootageID, selectedIDs.contains(focusedFootageID),
           let item = footage(id: focusedFootageID) {
            return item
        }
        return selectedFootage.first
    }

    var focusedMedia: PreviewMedia? {
        guard let footage = focusedFootage,
              footage.status == .available,
              let warehouse = warehouses.first(where: { $0.id == footage.warehouseID }),
              warehouse.isOnline
        else { return nil }
        return PreviewMedia(
            id: footage.id,
            url: footage.absoluteURL(warehouseRoot: warehouse.preference.url),
            kind: footage.mediaKind,
            filename: footage.filename,
            width: footage.width,
            height: footage.height,
            duration: footage.duration,
            fileSize: footage.size
        )
    }

    var canBeginTrim: Bool {
        guard selectedFootage.count == 1, let footage = focusedFootage, footage.status == .available,
              footage.mediaKind.canTrim, !footage.isTooSmallToPreview else { return false }
        return warehouses.first(where: { $0.id == footage.warehouseID })?.isOnline == true
    }

    var selectedMissingFootage: [Footage] {
        selectedFootage.filter { $0.status == .missing }
    }

    var visibleMissingIDs: Set<UUID> {
        Set(visibleResults.compactMap { $0.footage.status == .missing ? $0.id : nil })
    }

    /// Waveform for the clip in the player, or nil (setting off, image, offline or ejecting warehouse).
    func waveformRequest(for media: PreviewMedia?) -> AudioWaveformRequest? {
        guard let media else { return nil }
        return waveformRequest(footageID: media.id, url: media.url, kind: media.kind)
    }

    func waveformRequest(footage: Footage, url: URL) -> AudioWaveformRequest? {
        waveformRequest(footageID: footage.id, url: url, kind: footage.mediaKind)
    }

    private func waveformRequest(footageID: UUID, url: URL, kind: MediaKind) -> AudioWaveformRequest? {
        guard preference.showsAudioWaveform, kind != .image,
              let warehouse = warehouses.first(where: { $0.footageByID[footageID] != nil }),
              warehouse.isOnline, !ejectingWarehouseIDs.contains(warehouse.id)
        else { return nil }
        return AudioWaveformRequest(
            footageID: footageID,
            url: url,
            kind: kind,
            warehouseRoot: warehouse.preference.url
        )
    }

    func updateShowsAudioWaveform(_ on: Bool) {
        preference.showsAudioWaveform = on
        persistPreference()
    }

    func footage(id: UUID) -> Footage? {
        for warehouse in warehouses {
            if let footage = warehouse.footageByID[id] {
                return footage
            }
        }
        return nil
    }

    func onlineRoot(for footageID: UUID) -> URL? {
        guard let footage = self.footage(id: footageID),
              let warehouse = warehouses.first(where: { $0.id == footage.warehouseID }),
              warehouse.isOnline
        else { return nil }
        return warehouse.preference.url
    }

    func existingFileURL(for footageID: UUID) -> URL? {
        guard let footage = footage(id: footageID), footage.status == .available,
              let root = onlineRoot(for: footageID)
        else { return nil }
        return MediaFileDrag.existingFileURL(footage.absoluteURL(warehouseRoot: root))
    }

    func fileURLsForDrag(startingAt footageID: UUID) -> [URL] {
        let ids = MediaFileDrag.targetIDs(
            startingAt: footageID,
            selectedIDs: selectedIDs,
            visibleIDs: visibleResults.map(\.id)
        )
        return MediaFileDrag.urls(ids: ids, resolve: existingFileURL(for:))
    }

    func presentFocusedMedia() {
        if ItineraryPlayerPlacement.playerShowsMap(isItinerary: isShowingItineraryMap, isDualScreen: isDualScreen) {
            playback.unload()
            return
        }
        if isShowingItineraryMap, let focused = focusedFootage, let members = currentItinerary?.memberIDs, !members.contains(focused.id) {
            playback.unload()
            return
        }
        playback.present(focusedMedia)
    }

    func beginTrim() {
        guard canBeginTrim, let footage = focusedFootage,
              let warehouse = warehouses.first(where: { $0.id == footage.warehouseID })
        else { return }
        playback.pause()
        trimSession = TrimSession(
            footageID: footage.id,
            warehouseID: footage.warehouseID,
            url: footage.absoluteURL(warehouseRoot: warehouse.preference.url),
            filename: footage.filename
        )
    }

    func closeTrim() {
        trimSession = nil
    }

    func proposeDuplicateKeepLeft() {
        guard let pair = currentDuplicatePair() else { return }
        let members = duplicateMembers(pair)
        guard let keeper = members.first else { return }
        proposeDuplicateKeep(warehouseID: pair.0.id, group: pair.1, keeperID: keeper.id)
    }

    func proposeDuplicateKeepRight() {
        guard let pair = currentDuplicatePair() else { return }
        let members = duplicateMembers(pair)
        guard let keeper = members.last else { return }
        proposeDuplicateKeep(warehouseID: pair.0.id, group: pair.1, keeperID: keeper.id)
    }

    func proposeDuplicateKeep(warehouseID: UUID, group: DuplicateGroup, keeperID: UUID) {
        guard duplicatePendingDelete == nil else { return }
        // Only a group still in the list (its warehouse connected) can be acted on.
        guard DuplicateIndex.listed(group.id, in: scopedDuplicateGroups) != nil,
              let warehouse = warehouses.first(where: { $0.id == warehouseID }), warehouse.isOnline
        else { return }
        let members = duplicateMembers((warehouse, group))
        guard let keeper = members.first(where: { $0.id == keeperID }) ?? members.first else { return }
        duplicateSelectedGroupID = group.id
        selectedIDs = [keeper.id]
        focusedFootageID = keeper.id
        presentFocusedMedia()
        duplicatePendingDelete = DuplicateKeepRequest(
            warehouseID: warehouse.id,
            group: group,
            keeperID: keeper.id,
            keeperName: keeper.filename,
            otherCount: max(0, members.count - 1)
        )
    }

    func keepAllCurrentDuplicate() {
        guard duplicatePendingDelete == nil, let pair = currentDuplicatePair() else { return }
        let members = duplicateMembers(pair)
        guard let first = members.first else { return }
        resolveDuplicates(
            group: pair.1,
            warehouseID: pair.0.id,
            keeperID: first.id,
            unionTags: false,
            keepSeparate: true
        )
    }

    func confirmDuplicateTrash() {
        guard let pending = duplicatePendingDelete else { return }
        // Act on the group as listed now (a rescan may have changed its members), never on a vanished one.
        guard let current = DuplicateIndex.refreshed(pending, in: scopedDuplicateGroups) else {
            duplicatePendingDelete = nil
            return
        }
        resolveDuplicates(
            group: current.group,
            warehouseID: pending.warehouseID,
            keeperID: pending.keeperID,
            unionTags: true,
            keepSeparate: false,
            deleteOthers: true
        )
        duplicatePendingDelete = nil
    }

    func cancelDuplicateTrash() {
        duplicatePendingDelete = nil
    }

    private func currentDuplicatePair() -> (WarehouseRuntime, DuplicateGroup)? {
        if let resolved = resolvedDuplicateGroup(id: duplicateSelectedGroupID)
            ?? scopedDuplicateGroups.first,
           let warehouse = warehouses.first(where: { $0.id == resolved.warehouseID }) {
            return (warehouse, resolved.group)
        }
        return nil
    }

    private func resolvedDuplicateGroup(id: UUID?) -> ResolvedDuplicateGroup? {
        guard let id else { return nil }
        return scopedDuplicateGroups.first(where: { $0.id == id })
    }

    private func duplicateMembers(_ pair: (WarehouseRuntime, DuplicateGroup)) -> [Footage] {
        if let resolved = scopedDuplicateGroups.first(where: { $0.id == pair.1.id }) {
            return resolved.members
        }
        return pair.1.memberIDs.compactMap { pair.0.footageByID[$0] }
            .sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
    }

    var unresolvedDuplicateGroups: [(WarehouseRuntime, DuplicateGroup)] {
        scopedDuplicateGroups.compactMap { item in
            guard let warehouse = warehouses.first(where: { $0.id == item.warehouseID }) else { return nil }
            return (warehouse, item.group)
        }
    }

    func selectDuplicateMember(_ id: UUID) {
        selectedIDs = [id]
        focusedFootageID = id
    }

    func confirmRetouch(_ pair: RetouchCandidate) {
        guard let latitude = pair.original.latitude, let longitude = pair.original.longitude else { return }
        writeFootageGPS(
            pair.edited,
            latitude: latitude,
            longitude: longitude,
            altitude: pair.original.altitude,
            source: .user,
            original: pair.original
        )
        addTags([TagAssignment.retouch], to: [pair.edited.id])
        refreshItineraryMapSnapshot()
        statusMessage = String(localized: "retouch.confirmed")
    }

    func declineRetouch(_ pair: RetouchCandidate) {
        guard let index = warehouses.firstIndex(where: { $0.id == pair.warehouseID }) else { return }
        var declined = warehouses[index].declinedRetouchIDs
        declined.insert(pair.edited.id)
        warehouses[index] = warehouses[index].updating(declinedRetouchIDs: declined)
        do {
            try RetouchStore.save(declined, root: warehouses[index].preference.url)
        } catch {
            statusMessage = error.localizedDescription
            return
        }
        rebuildVisibleResults()
        refreshItineraryMapSnapshot()
        statusMessage = String(localized: "retouch.declined")
    }

    var workFolderNames: [String] {
        workFolders
            .sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
            .map(\.folderName)
    }

    var workFolderSummary: String {
        workFolderNames.joined(separator: "、")
    }

    func isWorkFolder(_ ref: FolderRef) -> Bool {
        workFolders.contains(ref)
    }

    func toggleWorkFolder(_ ref: FolderRef) {
        if workFolders.contains(ref) {
            workFolders.remove(ref)
        } else {
            workFolders.insert(ref)
        }
    }

    func clearWorkFolders() {
        workFolders = []
        if case .warehouseFolder(let id, _) = sidebarSelection {
            sidebarSelection = .warehouse(id)
        }
    }

    private func syncWorkFolders(from selection: SidebarSelection) {
        switch selection {
        case .warehouseFolder(let id, let path):
            let ref = FolderRef(warehouseID: id, relativePath: path)
            if !workFolders.contains(ref) {
                workFolders = [ref]
            }
        case .warehouse, .gpx, .itinerary:
            workFolders = []
        default:
            break
        }
    }

    func start() {
        do {
            preference = try store.load()
        } catch {
            preference = .empty
            statusMessage = error.localizedDescription
        }
        refreshOnlineState()
        localAIStore.cleanupLegacyJoyTag()
        refreshLocalAIModels()
        reloadFootage()
        volumeMonitor.start { [weak self] event in
            Task { @MainActor in
                guard let self else { return }
                switch event {
                case .mounted(let volumeURL):
                    self.reconnectEjected(onMounted: WarehouseEject.volumeKey(forMounted: volumeURL))
                case .unmounted(let volumeURL):
                    // The volume is gone, so only its path is known now.
                    self.manuallyEjected = WarehouseEject.markingUnmounted(
                        self.manuallyEjected,
                        unmounted: volumeURL.map { VolumeKey(path: $0.path) }
                    )
                }
                self.refreshOnlineState()
                self.refreshLocalAIModels()
                self.reloadFootage()
                if Date() < self.suppressVolumeReconcileUntil { return }
                await self.reconcileOnlineWarehouses()
            }
        }
        Task {
            await reconcileOnlineWarehouses()
        }
        installPlaybackKeys()
        refreshAttachedDisplays()
        installScreenObserver()
        syncMCPServer()
    }

    func stop() {
        mcp.stop()
        volumeMonitor.stop()
        aiTags.cancelInFlightSuggest()
        clipTask?.cancel()
        if let modelsMoveTask {
            // Give the move a moment to remove what it has written so far.
            modelsMoveTask.cancel()
            _ = modelsMoveFiles.wait(timeout: .now() + 5)
        }
        removePlaybackKeys()
        removeScreenObserver()
        playback.unload()
        trimSession = nil
        isDualScreen = false
        openPlayerStage = false
    }

    func refreshOnlineState() {
        if !manuallyEjected.isEmpty {
            // A released warehouse whose folder disappeared has seen its volume unmount, notification or not.
            let gone = Set(preference.warehouses.filter { manuallyEjected[$0.id] != nil && !store.isOnline($0) }.map(\.id))
            if !gone.isEmpty {
                manuallyEjected = WarehouseEject.markingUnmounted(manuallyEjected, unmounted: nil, folderGone: gone)
            }
        }
        let onlineBefore = warehouses.map { [$0.id: $0.isOnline] }
        warehouses = preference.warehouses.map { item in
            let existing = warehouses.first(where: { $0.id == item.id })
            let online = isAvailable(item)
            if online {
                beginSecurityScope(item)
            } else if !ejectHoldingFilesIDs.contains(item.id) {
                releaseFiles(of: item.id)
            }
            if let existing {
                return existing.updating(isOnline: online)
            }
            return WarehouseRuntime(
                preference: item,
                isOnline: online,
                isReconciling: false,
                footage: [],
                groups: [],
                gpx: GPXLibrary.load(root: item.url),
                itineraries: ItineraryStore.load(root: item.url),
                declinedRetouchIDs: RetouchStore.load(root: item.url)
            )
        }
        refreshWarehouseVolumes()
        // Duplicate groups and the sidebar count follow online state right away, even before the next reload.
        if warehouses.map({ [$0.id: $0.isOnline] }) != onlineBefore {
            rebuildVisibleResults()
        }
        // 直接拔線時沒有退出流程幫忙換選取；正在看的行程倉庫離線了，就換到「全部」，也不寫回鏡頭位置。
        let offlineIDs = Set(warehouses.filter { !$0.isOnline }.map(\.id))
        if let fallback = ItineraryOfflinePolicy.fallbackSelection(sidebarSelection, offlineWarehouseIDs: offlineIDs) {
            sidebarSelection = fallback
        }
        if let pending = pendingItineraryDelete, offlineIDs.contains(pending.warehouseID) {
            pendingItineraryDelete = nil
        }
        if let pending = pendingMissingDeleteIDs,
           pending.contains(where: { footage(id: $0).map { offlineIDs.contains($0.warehouseID) } ?? true }) {
            pendingMissingDeleteIDs = nil
        }
        if let prompt = itineraryRenamePrompt, offlineIDs.contains(prompt.warehouseID) {
            itineraryRenamePrompt = nil
        }
    }

    /// Online in RollTag: the folder is there, the user has not ejected it, and no eject is under way.
    private func isAvailable(_ item: WarehousePreference) -> Bool {
        WarehouseEject.isAvailable(
            item.id,
            folderExists: store.isOnline(item),
            ejected: ejectingWarehouseIDs.union(manuallyEjected.keys)
        )
    }

    private func beginSecurityScope(_ item: WarehousePreference) {
        guard securityScopes[item.id] == nil else { return }
        guard let url = store.securityScopedURL(for: item) else { return }
        if url.startAccessingSecurityScopedResource() {
            securityScopes[item.id] = url
        }
    }

    /// Closes the database and ends security-scoped access. Reopened by `openDatabase` when the warehouse is back.
    private func releaseFiles(of id: UUID) {
        if let db = databases.removeValue(forKey: id) {
            db.close()
        }
        if let url = securityScopes.removeValue(forKey: id) {
            url.stopAccessingSecurityScopedResource()
        }
    }

    private func refreshWarehouseVolumes() {
        var next: [UUID: WarehouseVolume] = [:]
        for warehouse in warehouses where warehouse.isOnline {
            if let volume = WarehouseEject.volume(for: warehouse.preference.url) {
                next[warehouse.id] = volume
            }
        }
        if next != warehouseVolumes {
            warehouseVolumes = next
        }
    }

    // MARK: - Eject

    /// ⏏ on the row: online, on a non-boot volume. Ejecting only makes RollTag let go of this warehouse.
    func showsEjectButton(for warehouse: WarehouseRuntime) -> Bool {
        warehouse.isOnline && warehouseVolumes[warehouse.id]?.canEject == true
    }

    /// 「重新連上」 replaces ⏏ on a warehouse the user ejected in RollTag.
    func isManuallyEjected(_ warehouseID: UUID) -> Bool {
        manuallyEjected[warehouseID] != nil
    }

    var isEjecting: Bool { !ejectInProgressIDs.isEmpty }

    /// How long eject results stay in the status line.
    static let ejectStatusSeconds = 15.0

    func isEjectingWarehouse(_ warehouseID: UUID) -> Bool {
        ejectInProgressIDs.contains(warehouseID)
    }

    private var selectedWarehouse: WarehouseRuntime? {
        guard let id = WarehouseEject.warehouseID(of: sidebarSelection) else { return nil }
        return warehouses.first(where: { $0.id == id })
    }

    /// Warehouse menu item: 「退出所選倉庫」, or 「重新連上所選倉庫」 for one ejected in RollTag.
    var selectedWarehouseMenuTitle: String {
        if let warehouse = selectedWarehouse, isManuallyEjected(warehouse.id) {
            return String(localized: "warehouse.reconnect.menu")
        }
        return String(localized: "warehouse.eject.menu")
    }

    var canEjectOrReconnectSelectedWarehouse: Bool {
        guard !isEjecting, let warehouse = selectedWarehouse else { return false }
        return isManuallyEjected(warehouse.id) || showsEjectButton(for: warehouse)
    }

    /// Menu item / ⌘E. Typing ⌘E inside the search field or notes does nothing.
    func ejectOrReconnectSelectedWarehouse() {
        let isKeyEquivalent = NSApp.currentEvent?.type == .keyDown
        if WarehouseEject.ignoresMenuEject(isKeyEquivalent: isKeyEquivalent, firstResponder: NSApp.keyWindow?.firstResponder) {
            return
        }
        guard canEjectOrReconnectSelectedWarehouse, let warehouse = selectedWarehouse else { return }
        if isManuallyEjected(warehouse.id) {
            reconnectWarehouse(warehouse.id)
        } else {
            requestEject(warehouseID: warehouse.id)
        }
    }

    func requestEject(warehouseID: UUID) {
        guard !isEjecting, let warehouse = warehouses.first(where: { $0.id == warehouseID }),
              showsEjectButton(for: warehouse)
        else { return }
        if let refusal = ejectRefusal(warehouse) {
            showTemporaryStatus(refusal)
            return
        }
        Task { await releaseWarehouse(warehouseID) }
    }

    /// 「重新連上」: RollTag reads the warehouse again (if its folder is there) and rescans it.
    func reconnectWarehouse(_ warehouseID: UUID) {
        guard manuallyEjected.removeValue(forKey: warehouseID) != nil,
              let warehouse = warehouses.first(where: { $0.id == warehouseID })
        else { return }
        unblockThumbnails(warehouseID)
        refreshOnlineState()
        reloadFootage()
        thumbRefreshToken += 1
        let name = warehouse.preference.name
        if warehouses.first(where: { $0.id == warehouseID })?.isOnline == true {
            showTemporaryStatus(String(format: String(localized: "warehouse.reconnect.done"), locale: .current, name))
            Task { await reconcile(warehouseID: warehouseID) }
        } else {
            showTemporaryStatus(String(format: String(localized: "warehouse.reconnect.missing"), locale: .current, name))
        }
    }

    /// Reasons not to start: a trim export is writing, or AI tagging runs / waits for confirmation on this
    /// warehouse's clips. AI work in other warehouses is left alone.
    private func ejectRefusal(_ warehouse: WarehouseRuntime) -> String? {
        let name = warehouse.preference.name
        if isBusy, !isAITagging {
            return String(format: String(localized: "warehouse.eject.busy"), locale: .current, name)
        }
        let warehouseOf: (UUID) -> UUID? = { [self] id in footage(id: id)?.warehouseID }
        let pendingIDs = Set(pendingAINovelTags.keys).union(pendingAIBeforeKeys.keys)
        let block = WarehouseEject.aiBlock(
            ejected: [warehouse.id],
            runningWarehouseIDs: aiTaggingFootageIDs.compactMap(warehouseOf),
            pendingWarehouseIDs: pendingIDs.compactMap(warehouseOf),
            pendingConfirmation: pendingAIConfirmation
        )
        switch block {
        case .running:
            return String(format: String(localized: "warehouse.eject.aiRunning"), locale: .current, name)
        case .pendingConfirmation:
            return String(format: String(localized: "warehouse.eject.aiPending"), locale: .current, name)
        case nil:
            return nil
        }
    }

    /// Eject status that scans in other warehouses don't wipe. With `seconds` it clears itself;
    /// without, it stays until the eject replaces it (progress).
    private func setStickyStatus(_ message: String, seconds: Double? = nil) {
        stickyStatusMessage = message
        statusMessage = message
        guard let seconds else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self, self.stickyStatusMessage == message else { return }
            self.stickyStatusMessage = nil
            if self.statusMessage == message {
                self.statusMessage = ""
            }
        }
    }

    private func ejectCandidates() -> [EjectCandidate] {
        warehouses.map { warehouse in
            EjectCandidate(
                id: warehouse.id,
                name: warehouse.preference.name,
                isOnline: warehouse.isOnline,
                volume: warehouseVolumes[warehouse.id]?.key
            )
        }
    }

    /// Lets go of every file RollTag holds in this one warehouse. Never unmounts anything: other warehouses on
    /// the same disk stay online, and the disk itself is ejected in Finder. `requestEject` checks the ⏏ policy
    /// (boot disk never) before calling this; tests call it directly.
    func releaseWarehouse(_ warehouseID: UUID) async {
        guard !isEjecting, let warehouse = warehouses.first(where: { $0.id == warehouseID }), warehouse.isOnline,
              let volume = warehouseVolumes[warehouseID]
        else { return }
        if let refusal = ejectRefusal(warehouse) {
            showTemporaryStatus(refusal)
            return
        }
        let ids: Set<UUID> = [warehouseID]
        let name = warehouse.preference.name
        let root = warehouse.preference.url
        let interruptedScan = activeReconcileIDs.contains(warehouseID)
        stickyStatusMessage = nil
        ejectInProgressIDs = ids
        setStickyStatus(String(format: String(localized: "warehouse.eject.progress"), locale: .current, name))

        // Selection first, while the warehouse is still online: leaving an itinerary (sidebarSelection didSet)
        // writes its map region to itineraries.json.
        if let fallback = WarehouseEject.fallbackSelection(sidebarSelection, ejected: ids) {
            sidebarSelection = fallback
        }
        dropPrompts(for: ids)

        // From here on it counts as offline, so focus, the player, hover autoplay, trim and the duplicates
        // player cannot open its files again. The database stays open until its scan has stopped.
        ejectHoldingFilesIDs = ids
        ejectingWarehouseIDs.formUnion(ids)
        ejectAbortFlags.insert([warehouseID])
        ThumbnailWriteGate.shared.block(root: root)
        refreshOnlineState()
        reloadFootage()
        thumbRefreshToken += 1
        releasePlayback(for: ids, root: root)

        let idle = await waitForWarehouseScans(ids, timeout: 20)
        ejectHoldingFilesIDs = []
        guard idle else {
            restoreAfterEject(warehouseID, rescan: interruptedScan)
            setStickyStatus(
                String(format: String(localized: "warehouse.eject.stillScanning"), locale: .current, name),
                seconds: Self.ejectStatusSeconds
            )
            return
        }

        // Close the SQLite file (WAL checkpointed), end security-scoped access, and check the player once more.
        releaseFiles(of: warehouseID)
        releasePlayback(for: ids, root: root)
        manuallyEjected[warehouseID] = ReleasedWarehouse(volume: volume.key)
        ejectingWarehouseIDs.remove(warehouseID)
        ejectAbortFlags.remove([warehouseID])
        ejectInProgressIDs = []
        refreshOnlineState()
        reloadFootage()

        let message: String
        // The ejected warehouse is offline now, so its volume is no longer listed: use the one captured above.
        let candidates = ejectCandidates().map { candidate in
            var candidate = candidate
            if candidate.id == warehouseID { candidate.volume = volume.key }
            return candidate
        }
        let modelsInUse = modelVolumesInUse().contains { $0.matches(volume.key) }
        switch WarehouseEject.result(target: warehouseID, candidates: candidates) {
        case .safeToEjectInFinder where modelsInUse:
            message = String(format: String(localized: "warehouse.eject.doneModels"), locale: .current, name)
        case .safeToEjectInFinder:
            message = String(format: String(localized: "warehouse.eject.done"), locale: .current, name)
        case .siblingsStillOnline(let siblings):
            let names = WarehouseEject.quotedNames(
                siblings,
                quote: String(localized: "warehouse.eject.nameQuote"),
                separator: String(localized: "warehouse.eject.nameSeparator")
            )
            let siblingsText = String(format: String(localized: "warehouse.eject.doneSiblings"), locale: .current, name, names)
            message = modelsInUse ? siblingsText + "\n" + String(localized: "warehouse.eject.modelsNote") : siblingsText
        }
        setStickyStatus(message, seconds: Self.ejectStatusSeconds)
    }

    /// Back online after a cancelled eject. A scan that ignored the stop request keeps its abort flag until it
    /// exits, so its partial results are dropped; then the warehouse is rescanned.
    private func restoreAfterEject(_ warehouseID: UUID, rescan: Bool) {
        let stillRunning = activeReconcileIDs.contains(warehouseID)
        if !stillRunning {
            ejectAbortFlags.remove([warehouseID])
        }
        ejectingWarehouseIDs.remove(warehouseID)
        ejectHoldingFilesIDs = []
        ejectInProgressIDs = []
        unblockThumbnails(warehouseID)
        refreshOnlineState()
        reloadFootage()
        thumbRefreshToken += 1
        guard rescan || stillRunning else { return }
        Task {
            while activeReconcileIDs.contains(warehouseID) {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            ejectAbortFlags.remove([warehouseID])
            await reconcile(warehouseID: warehouseID)
        }
    }

    /// A volume mounted again after it was seen unmounted: warehouses released from it come back.
    /// Other volumes, and remounts with no unmount seen (sleep / wake), bring nothing back.
    private func reconnectEjected(onMounted volume: VolumeKey?) {
        for id in WarehouseEject.reconnectedByMount(volume, released: manuallyEjected) {
            manuallyEjected[id] = nil
            unblockThumbnails(id)
        }
    }

    private func unblockThumbnails(_ warehouseID: UUID) {
        guard let item = preference.warehouses.first(where: { $0.id == warehouseID }) else { return }
        ThumbnailWriteGate.shared.unblock(root: item.url)
    }

    /// Why an offline warehouse's itineraries are closed: released in RollTag, or really unplugged.
    func itineraryUnavailableReason(warehouseID: UUID) -> ItineraryUnavailableReason {
        WarehouseEject.itineraryUnavailableReason(releasedInRollTag: isManuallyEjected(warehouseID))
    }

    private func showItineraryRefusal(warehouseID: UUID, _ key: KeyPath<ItineraryUnavailableReason, String>) {
        let reason = itineraryUnavailableReason(warehouseID: warehouseID)
        showTemporaryStatus(String(localized: String.LocalizationValue(reason[keyPath: key])))
    }

    func itineraryOfflineMenuText(_ warehouse: WarehouseRuntime) -> String {
        String(localized: String.LocalizationValue(itineraryUnavailableReason(warehouseID: warehouse.id).menuKey))
    }

    private func waitForWarehouseScans(_ ids: Set<UUID>, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if activeReconcileIDs.isDisjoint(with: ids) { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    /// Unloads the player (also fullscreen and the dual-screen stage) and closes trim when they show media from
    /// the warehouse.
    private func releasePlayback(for ids: Set<UUID>, root: URL) {
        let inWarehouse: (URL) -> Bool = { WarehouseEject.isURL($0, inside: root) }
        if let media = playback.media, inWarehouse(media.url) {
            playback.unload()
        }
        waveforms.release(root: root)
        if let session = trimSession, ids.contains(session.warehouseID) || inWarehouse(session.url) {
            trimSession = nil
        }
        let ejectedFootage: (UUID) -> Bool = { [self] id in
            guard let footage = footage(id: id) else { return false }
            return ids.contains(footage.warehouseID)
        }
        if let focused = focusedFootageID, ejectedFootage(focused) {
            focusedFootageID = nil
        }
        let kept = selectedIDs.filter { !ejectedFootage($0) }
        if kept.count != selectedIDs.count {
            selectedIDs = kept
        }
    }

    /// Prompts that would write into an ejected warehouse are closed without saving.
    private func dropPrompts(for ids: Set<UUID>) {
        if let pending = duplicatePendingDelete, ids.contains(pending.warehouseID) {
            duplicatePendingDelete = nil
        }
        if let prompt = folderTimeOffsetPrompt, ids.contains(prompt.warehouseID) {
            folderTimeOffsetPrompt = nil
        }
        if let prompt = itineraryRenamePrompt, ids.contains(prompt.warehouseID) {
            itineraryRenamePrompt = nil
        }
        if let pending = pendingItineraryDelete, ids.contains(pending.warehouseID) {
            pendingItineraryDelete = nil
        }
        if let pending = pendingMissingDeleteIDs,
           pending.contains(where: { footage(id: $0).map { ids.contains($0.warehouseID) } ?? false }) {
            pendingMissingDeleteIDs = nil
        }
        isPinningItineraryLocation = false
    }

    func addWarehouse(url: URL) {
        let bookmark = store.bookmark(for: url)
        preference = store.addWarehouse(named: url.lastPathComponent, path: url.path, bookmark: bookmark, to: preference)
        persistPreference()
        refreshOnlineState()
        Task { await reconcileOnlineWarehouses() }
    }

    func renameWarehouse(id: UUID, name: String) {
        preference = store.updateWarehouse(id: id, name: name, in: preference)
        persistPreference()
        refreshOnlineState()
    }

    func updateWarehouse(id: UUID, name: String?, path: String?) {
        var bookmark: Data?
        if let path {
            bookmark = store.bookmark(for: URL(fileURLWithPath: path))
        }
        if let path, preference.warehouses.first(where: { $0.id == id })?.path != path {
            // A different folder was never allowed for AI apps; the user turns it on again.
            preference.mcp.allowedWarehouseIDs.remove(id)
        }
        preference = store.updateWarehouse(id: id, name: name, path: path, bookmark: bookmark, in: preference)
        persistPreference()
        refreshOnlineState()
        if path != nil {
            Task { await reconcileOnlineWarehouses() }
        }
    }

    func updateLocalAIEnabled(_ on: Bool) {
        preference = store.updateLocalAIEnabled(on, in: preference)
        persistPreference()
    }

    /// Takes effect with the next tagging run. The running one keeps the model it started with.
    func updateLocalAIScheme(_ scheme: LocalAIScheme) {
        guard LocalAIScheme.allCases.contains(scheme), !isAITagging else { return }
        preference = store.updateLocalAIScheme(scheme, in: preference)
        persistPreference()
    }

    func isLocalAIModelDownloading(_ scheme: LocalAIScheme) -> Bool {
        localAIDownloadProgress[scheme] != nil
    }

    func downloadLocalAIModel(
        _ scheme: LocalAIScheme,
        onCompletion: (@MainActor () -> Void)? = nil
    ) {
        guard localAIDownloadProgress[scheme] == nil else { return }
        refreshLocalAIModels()
        if activeModelsMove != nil {
            showTemporaryStatus(LocalModelsBlock.moving.message)
            return
        }
        if let disk = localAIModels.location.missingDisk {
            showTemporaryStatus(LocalModelsError.diskMissing(disk).localizedDescription)
            return
        }
        pendingModelsChange = nil
        localAIDownloadProgress[scheme] = 0.0
        localAIDownloadError[scheme] = nil
        let modelStore = localAIStore
        Task {
            do {
                try await modelInstaller.ensureInstalled(scheme: scheme, store: modelStore) { fraction in
                    Task { @MainActor in
                        // A late report must not make a finished download look like a running one.
                        guard self.localAIDownloadProgress[scheme] != nil else { return }
                        self.localAIDownloadProgress[scheme] = fraction
                    }
                }
                Task { @MainActor in
                    self.localAIDownloadProgress.removeValue(forKey: scheme)
                    self.localAIDownloadError.removeValue(forKey: scheme)
                    self.refreshLocalAIModels()
                    onCompletion?()
                }
            } catch {
                Task { @MainActor in
                    self.localAIDownloadProgress.removeValue(forKey: scheme)
                    self.refreshLocalAIModels()
                    if !(error is CancellationError) {
                        self.localAIDownloadError[scheme] = error.localizedDescription
                        self.showTemporaryStatus(error.localizedDescription)
                    }
                }
            }
        }
    }

    func cancelLocalAIDownload(_ scheme: LocalAIScheme) {
        Task {
            await modelInstaller.cancel(scheme: scheme)
            await MainActor.run {
                self.localAIDownloadProgress.removeValue(forKey: scheme)
                self.localAIDownloadError.removeValue(forKey: scheme)
            }
        }
    }

    var isAITagging: Bool { isBusy && !aiTaggingFootageIDs.isEmpty }

    func deleteLocalAIModel(_ scheme: LocalAIScheme) {
        guard let spec = LocalAIStore.spec(for: scheme) else { return }
        guard !isAITagging else {
            showTemporaryStatus(String(localized: "models.delete.tagging"))
            return
        }
        guard activeModelsMove == nil else {
            showTemporaryStatus(LocalModelsBlock.moving.message)
            return
        }
        defer { refreshLocalAIModels() }
        do {
            let kept = try localAIStore.delete(spec)
            localAIDownloadProgress.removeValue(forKey: scheme)
            localAIDownloadError.removeValue(forKey: scheme)
            showTemporaryStatus(
                kept.map { String(format: String(localized: "settings.ai.local.deletedKept"), locale: .current, $0) }
                    ?? String(localized: "settings.ai.local.deleted")
            )
        } catch {
            showTemporaryStatus(error.localizedDescription)
        }
    }

    // MARK: - Models folder

    var localAIStore: LocalAIStore {
        LocalAIStore(home: store.modelsHome, customPath: preference.ai.modelsFolder, volumes: modelVolumes)
    }

    func refreshLocalAIModels() {
        let next = localAIStore.status()
        guard next != localAIModels else { return }
        // "Connect the disk" and the like stop being true once the disk is there.
        if next.location != localAIModels.location { modelsFolderNotice = nil }
        localAIModels = next
    }

    /// The models folder stays where it is while something reads or writes it.
    var modelsFolderBlock: LocalModelsBlock? {
        if activeModelsMove != nil { return .moving }
        if !localAIDownloadProgress.isEmpty { return .downloading }
        if isAITagging { return .tagging }
        return nil
    }

    func chooseModelsFolder() {
        guard modelsFolderBlock == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "models.folder.choosePrompt")
        panel.message = String(localized: "models.folder.chooseMessage")
        if case .ready(let url) = localAIModels.location { panel.directoryURL = url }
        if panel.runModal() == .OK, let url = panel.url {
            requestModelsFolder(url)
        }
    }

    func revealModelsFolder() {
        refreshLocalAIModels()
        switch localAIModels.location {
        case .ready(let url):
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .notCreated(let url):
            NSWorkspace.shared.open(URL(fileURLWithPath: LocalModelPath.nearestExisting(url.path)))
        case .diskMissing(let disk, _):
            modelsFolderNotice = LocalModelsNotice(
                text: LocalModelsError.diskMissing(disk).localizedDescription, isError: true
            )
        }
    }

    /// Checks a new models folder (nil: back to the default). Changes the setting right away when there is nothing
    /// to move, otherwise leaves the question in `pendingModelsChange`.
    func requestModelsFolder(_ chosen: URL?) {
        pendingModelsChange = nil
        modelsFolderNotice = nil
        if let block = modelsFolderBlock {
            modelsFolderNotice = LocalModelsNotice(text: block.message, isError: true)
            return
        }
        let current = localAIStore
        let from = current.location().url.path
        do {
            let to: String
            if let chosen {
                to = try current.checkedFolder(for: chosen, warehouses: preference.warehouses)
            } else {
                to = try current.checkedDefaultFolder(warehouses: preference.warehouses)
            }
            // Picking the default folder, or what it links to, is the default.
            let isDefault = chosen == nil || LocalModelPath.isSame(to, current.defaultRoot.path)
            var movable = current.movableModels()
            // Asked only when there is something to move: it may write a probe file into both folders.
            if !movable.models.isEmpty, try current.isSamePlace(from, to) { movable = ([], 0) }
            let change = LocalModelsChange(
                customPath: isDefault ? nil : to, from: from, to: to, models: movable.models, bytes: movable.bytes
            )
            if change.models.isEmpty {
                changeModelsFolder(change)
            } else {
                pendingModelsChange = change
            }
        } catch {
            modelsFolderNotice = LocalModelsNotice(text: error.localizedDescription, isError: true)
        }
    }

    /// 「只改位置」: files stay where they are.
    func changeModelsFolder(_ change: LocalModelsChange) {
        pendingModelsChange = nil
        if let block = modelsFolderBlock {
            modelsFolderNotice = LocalModelsNotice(text: block.message, isError: true)
            return
        }
        let text: String
        if !change.models.isEmpty {
            text = String(format: String(localized: "models.folder.changedLeft"), locale: .current, change.from)
        } else if let disk = localAIStore.location().missingDisk, !LocalModelPath.isSame(change.from, change.to) {
            text = String(format: String(localized: "models.folder.changedOldMissing"), locale: .current, disk)
        } else {
            text = String(localized: "models.folder.changed")
        }
        do {
            try saveModelsFolder(change)
            modelsFolderNotice = LocalModelsNotice(text: text, isError: false)
        } catch {
            modelsFolderNotice = LocalModelsNotice(text: error.localizedDescription, isError: true)
        }
    }

    /// 「搬過去」. The setting only changes once everything is verified in the new place.
    func moveModels(_ change: LocalModelsChange) {
        pendingModelsChange = nil
        if let block = modelsFolderBlock {
            modelsFolderNotice = LocalModelsNotice(text: block.message, isError: true)
            return
        }
        modelsFolderNotice = nil
        modelsMoveProgress = 0
        activeModelsMove = change
        modelsMoveTask = Task { await runModelsMove(change) }
    }

    func cancelModelsMove() {
        modelsMoveTask?.cancel()
    }

    /// For tests: returns when no move is running.
    func waitForModelsMove() async {
        await modelsMoveTask?.value
    }

    private func runModelsMove(_ change: LocalModelsChange) async {
        let mover = LocalModelsMover(
            from: change.from, to: change.to, models: change.models, store: localAIStore, freeSpace: modelFreeSpace
        )
        let files = modelsMoveFiles
        files.enter()
        let worker = Task.detached(priority: .userInitiated) { () throws -> LocalModelsMover.Receipt in
            defer { files.leave() }
            return try mover.copy { fraction in
                Task { @MainActor in
                    guard self.activeModelsMove == change else { return }
                    self.modelsMoveProgress = max(self.modelsMoveProgress, fraction)
                }
            }
        }
        var notice: LocalModelsNotice
        do {
            let receipt = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            do {
                try Task.checkCancellation()
                try saveModelsFolder(change)
            } catch {
                await Task.detached { mover.undo(receipt) }.value
                throw error
            }
            let left = await Task.detached { mover.removeSources(receipt) }.value
            let separator = String(localized: "warehouse.eject.nameSeparator")
            // Nothing copied: both places turned out to show the same files.
            var lines = [String(localized: receipt.sources.isEmpty ? "models.folder.changed" : "models.move.done")]
            if !left.files.isEmpty {
                let files = left.files.joined(separator: separator)
                lines = [String(format: String(localized: "models.move.doneLeft"), locale: .current, files)]
            }
            if !left.partials.isEmpty {
                let partials = left.partials.joined(separator: separator)
                lines.append(String(format: String(localized: "models.move.keptPartial"), locale: .current, partials))
            }
            if !left.folders.isEmpty {
                let folders = left.folders.joined(separator: separator)
                lines.append(String(format: String(localized: "models.move.keptOwn"), locale: .current, folders))
            }
            notice = LocalModelsNotice(text: lines.joined(separator: "\n"), isError: false)
        } catch is CancellationError {
            notice = LocalModelsNotice(text: String(localized: "models.move.cancelled"), isError: false)
        } catch {
            notice = LocalModelsNotice(
                text: String(format: String(localized: "models.move.failed"), locale: .current, error.localizedDescription),
                isError: true
            )
        }
        activeModelsMove = nil
        modelsMoveTask = nil
        refreshLocalAIModels()
        modelsFolderNotice = notice
        showTemporaryStatus(notice.text)
    }

    /// Writes the setting, making a `RollTagModels` folder picked by its disk. On failure nothing has changed.
    private func saveModelsFolder(_ change: LocalModelsChange) throws {
        var made: [String] = []
        if change.customPath != nil {
            made = try localAIStore.createFolders(change.to)
        }
        var next = preference
        next.ai.modelsFolder = change.customPath
        do {
            try store.save(next)
        } catch {
            made.reversed().forEach { rmdir($0) }
            throw error
        }
        preference = next
        refreshLocalAIModels()
    }

    /// Volumes a running download or move may still have model files open on. Otherwise RollTag holds none there.
    private func modelVolumesInUse() -> [VolumeKey] {
        var folders: [String] = []
        if let move = activeModelsMove { folders += [move.from, move.to] }
        if !localAIDownloadProgress.isEmpty || clipRun != nil { folders.append(localAIStore.location().url.path) }
        return folders.compactMap {
            WarehouseEject.volume(for: URL(fileURLWithPath: LocalModelPath.nearestExisting($0)))?.key
        }
    }

    /// The disk with the models was connected (or not) while the prompt was open: look again.
    func retryMissingModelPrompt() {
        guard let prompt = missingLocalModelPrompt else { return }
        missingLocalModelPrompt = nil
        Task { await tagWithAI(ids: prompt.targetIDs, requireConfirmation: prompt.requireConfirmation) }
    }

    func downloadAndTagWithMissingModel() {
        guard let prompt = missingLocalModelPrompt else { return }
        let targetScheme = prompt.scheme
        let targetIDs = prompt.targetIDs
        let reqConfirm = prompt.requireConfirmation
        downloadLocalAIModel(targetScheme) { [weak self] in
            guard let self else { return }
            self.missingLocalModelPrompt = nil
            Task { await self.tagWithAI(ids: targetIDs, requireConfirmation: reqConfirm) }
        }
    }

    func useAppleVisionForMissingModel() {
        guard let prompt = missingLocalModelPrompt else { return }
        let targetIDs = prompt.targetIDs
        let reqConfirm = prompt.requireConfirmation
        missingLocalModelPrompt = nil
        Task { await tagWithAI(ids: targetIDs, requireConfirmation: reqConfirm, overrideScheme: .appleVision) }
    }

    func useCloudFallbackForMissingModel() {
        guard let prompt = missingLocalModelPrompt else { return }
        let targetIDs = prompt.targetIDs
        let reqConfirm = prompt.requireConfirmation
        missingLocalModelPrompt = nil
        if preference.ai.cloudTaggingRoutes().isEmpty {
            showTemporaryStatus(String(localized: "ai.missingKey"))
        } else {
            Task { await tagWithAI(ids: targetIDs, requireConfirmation: reqConfirm, skipLocalAI: true) }
        }
    }

    func cancelMissingModelPrompt() {
        if let prompt = missingLocalModelPrompt {
            cancelLocalAIDownload(prompt.scheme)
        }
        missingLocalModelPrompt = nil
    }

    func selectActiveCloudPlatform(_ provider: AIProvider?) {
        preference = store.updateActiveCloudPlatform(provider, in: preference)
        persistPreference()
    }

    func selectAIProvider(_ provider: AIProvider?) {
        selectActiveCloudPlatform(provider)
    }

    func updateUseJoyTag(_ on: Bool) {
        updateLocalAIEnabled(on)
    }

    func updateAIKey(provider: AIProvider, apiKey: String, model: String? = nil) {
        preference = store.updateAIKey(provider: provider, apiKey: apiKey, model: model, in: preference)
        persistPreference()
    }

    func updateSkipImplausibleCaptureDates(_ skip: Bool) {
        preference = store.updateSkipImplausibleCaptureDates(skip, in: preference)
        persistPreference()
    }

    func updateInvertTwoFingerPan(_ invert: Bool) {
        preference.invertTwoFingerPan = invert
        persistPreference()
    }

    var canEnlargeFont: Bool { preference.fontSizeStep < AppFontSize.maxStep }
    var canShrinkFont: Bool { preference.fontSizeStep > AppFontSize.minStep }

    func enlargeFont() {
        setFontSizeStep(preference.fontSizeStep + 1)
    }

    func shrinkFont() {
        setFontSizeStep(preference.fontSizeStep - 1)
    }

    func resetFontSize() {
        setFontSizeStep(AppFontSize.defaultStep)
    }

    private func setFontSizeStep(_ step: Int) {
        let next = AppFontSize.clamped(step)
        guard next != preference.fontSizeStep else { return }
        preference.fontSizeStep = next
        persistPreference()
    }

    func beginCapturingShortcut(_ action: ShortcutAction) {
        capturingShortcut = action
        shortcutCaptureMessage = ""
    }

    func cancelCapturingShortcut() {
        capturingShortcut = nil
        shortcutCaptureMessage = ""
    }

    func resetShortcut(_ action: ShortcutAction) {
        preference.shortcuts.set(nil, for: action)
        persistPreference()
        capturingShortcut = nil
        shortcutCaptureMessage = ""
    }

    func resetAllShortcuts() {
        preference.shortcuts = .empty
        persistPreference()
        capturingShortcut = nil
        shortcutCaptureMessage = ""
    }

    @discardableResult
    func addGlossaryPair(native: String, english: String) -> Bool {
        guard let next = preference.glossary.adding(native: native, english: english) else { return false }
        preference.glossary = next
        persistPreference()
        rebuildVisibleResults()
        return true
    }

    func updateGlossaryPair(id: UUID, native: String, english: String) {
        preference.glossary = preference.glossary.updating(id: id, native: native, english: english)
        persistPreference()
        rebuildVisibleResults()
    }

    func removeGlossaryPair(id: UUID) {
        preference.glossary = preference.glossary.removing(id: id)
        persistPreference()
        rebuildVisibleResults()
    }

    @discardableResult
    func applyCapturedShortcut(_ event: NSEvent) -> Bool {
        guard capturingShortcut != nil else { return false }
        if Self.isEditingText {
            cancelCapturingShortcut()
            return false
        }
        if event.keyCode == ShortcutKeys.escape {
            cancelCapturingShortcut()
            return true
        }
        let modifiers = event.modifierFlags.intersection(ShortcutBinding.significantModifiers)
        if modifiers.contains(.command) {
            shortcutCaptureMessage = String(localized: "settings.shortcuts.noCommand")
            return true
        }
        guard let action = capturingShortcut else { return true }
        let binding = ShortcutBinding(keyCode: event.keyCode, modifiers: modifiers)
        if let conflict = preference.shortcuts.conflict(assigning: binding, to: action) {
            let name = String(localized: String.LocalizationValue(conflict.localizationKey))
            shortcutCaptureMessage = String(format: String(localized: "settings.shortcuts.conflict"), locale: .current, name)
            return true
        }
        preference.shortcuts.set(binding, for: action)
        persistPreference()
        capturingShortcut = nil
        shortcutCaptureMessage = ""
        return true
    }

    func removeWarehouse(id: UUID) {
        if manuallyEjected.removeValue(forKey: id) != nil {
            unblockThumbnails(id)
        }
        preference = store.removeWarehouse(id: id, from: preference)
        preference.mcp.allowedWarehouseIDs.remove(id)
        releaseFiles(of: id)
        persistPreference()
        refreshOnlineState()
    }

    func chooseWarehouseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = String(localized: "warehouse.add")
        if panel.runModal() == .OK, let url = panel.url {
            addWarehouse(url: url)
        }
    }

    var canImportGPX: Bool {
        warehouses.contains(where: \.isOnline)
    }

    func chooseGPXFile(for warehouseID: UUID? = nil, folder: String = "", createItinerary: Bool = false) {
        guard let warehouse = gpxTargetWarehouse(id: warehouseID) else {
            statusMessage = String(localized: "gpx.import.needWarehouse")
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "gpx") ?? .xml]
        panel.prompt = String(localized: "gpx.import.choose")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importGPX(url: url, warehouse: warehouse, folder: folder, createItinerary: createItinerary)
    }

    func applyGPX(_ filename: String, toFolder path: String, warehouseID: UUID, selectGPX: Bool = true) {
        guard let warehouse = warehouses.first(where: { $0.id == warehouseID }), warehouse.isOnline else { return }
        guard let imported = warehouse.gpx.track(named: filename) else { return }
        let folder = WarehouseFolderTree.normalize(path)
        var assignments = warehouse.gpx.assignments
        assignments[folder] = filename
        do {
            try GPXAssignmentStore.save(assignments, root: warehouse.preference.url)
            let db = try openDatabase(for: warehouse.preference)
            var matching = 0
            var wrote = 0
            for footage in warehouse.footage {
                guard footage.status == .available else { continue }
                guard footage.mediaKind == .image || footage.mediaKind == .video else { continue }
                guard WarehouseFolderTree.contains(directoryPath: footage.directoryPath, folder: folder) else {
                    continue
                }
                guard GPXMatcher.assignedTrack(directoryPath: footage.directoryPath, assignments: assignments) == filename else {
                    continue
                }
                guard let adjusted = GPXMatcher.adjustedCapture(of: footage, offsets: warehouse.gpx.offsets) else {
                    continue
                }
                guard let point = imported.track.location(at: adjusted) else { continue }
                matching += 1
                var capture = footage.captureMetadata
                guard GPXMatcher.shouldWriteGPS(capture) else { continue }
                guard MediaMetadata.isUsableGPS(latitude: point.latitude, longitude: point.longitude) else {
                    continue
                }
                capture.latitude = point.latitude
                capture.longitude = point.longitude
                capture.altitude = point.altitude
                capture.gpsSource = .gpx
                try db.updateCaptureMetadata(id: footage.id, capture: capture)
                wrote += 1
            }
            reloadFootage()
            if selectGPX {
                sidebarSelection = .gpx(warehouseID, filename)
                statusMessage = String(
                    format: String(localized: "gpx.applied"),
                    locale: .current,
                    imported.displayName,
                    matching,
                    wrote
                )
            } else {
                statusMessage = String(
                    format: String(localized: "gpx.applied"),
                    locale: .current,
                    imported.displayName,
                    matching,
                    wrote
                )
            }
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func clearGPXAssignment(folder path: String, warehouseID: UUID) {
        guard let warehouse = warehouses.first(where: { $0.id == warehouseID }), warehouse.isOnline else { return }
        let folder = WarehouseFolderTree.normalize(path)
        var assignments = warehouse.gpx.assignments
        guard assignments.removeValue(forKey: folder) != nil else { return }
        do {
            try GPXAssignmentStore.save(assignments, root: warehouse.preference.url)
            reloadFootage()
            statusMessage = String(localized: "gpx.cleared")
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func beginFolderTimeOffset(warehouseID: UUID, folder: String) {
        guard let warehouse = warehouses.first(where: { $0.id == warehouseID }), warehouse.isOnline else { return }
        let path = WarehouseFolderTree.normalize(folder)
        let title = path.isEmpty
            ? warehouse.preference.name
            : (path as NSString).lastPathComponent
        folderTimeOffsetPrompt = FolderTimeOffsetPrompt(
            warehouseID: warehouseID,
            folder: path,
            folderTitle: title,
            offset: warehouse.gpx.offsets[path] ?? .zero
        )
    }

    func setFolderTimeOffset(_ offset: FolderTimeOffset, folder path: String, warehouseID: UUID) {
        guard let warehouse = warehouses.first(where: { $0.id == warehouseID }), warehouse.isOnline else { return }
        let folder = WarehouseFolderTree.normalize(path)
        var offsets = warehouse.gpx.offsets
        if offset.isZero {
            offsets.removeValue(forKey: folder)
        } else {
            offsets[folder] = offset
        }
        do {
            try GPXOffsetStore.save(offsets, root: warehouse.preference.url)
            reloadFootage()
            folderTimeOffsetPrompt = nil
            statusMessage = String(
                format: String(localized: "offset.set"),
                locale: .current,
                offset.summary()
            )
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func effectiveGPXFilename(warehouseID: UUID, folder: String) -> String? {
        warehouses.first(where: { $0.id == warehouseID }).flatMap {
            GPXMatcher.assignedTrack(directoryPath: folder, assignments: $0.gpx.assignments)
        }
    }

    func hasDirectGPXAssignment(warehouseID: UUID, folder: String) -> Bool {
        warehouses.first(where: { $0.id == warehouseID })?.gpx.assignments[WarehouseFolderTree.normalize(folder)] != nil
    }

    func gpxMatchCount(warehouse: WarehouseRuntime, filename: String) -> Int {
        guard warehouse.isOnline, let imported = warehouse.gpx.track(named: filename) else { return 0 }
        return warehouse.footage.filter {
            GPXMatcher.belongs(
                footage: $0,
                filename: filename,
                track: imported.track,
                assignments: warehouse.gpx.assignments,
                offsets: warehouse.gpx.offsets
            )
        }.count
    }

    func gpxDisplayName(warehouseID: UUID, filename: String) -> String {
        warehouses.first(where: { $0.id == warehouseID })?.gpx.track(named: filename)?.displayName
            ?? (filename as NSString).deletingPathExtension
    }

    var hasImportedGPX: Bool {
        warehouses.contains { !$0.gpx.tracks.isEmpty }
    }

    var hasItineraries: Bool {
        warehouses.contains { !$0.itineraries.isEmpty }
    }

    var isShowingItineraryMap: Bool {
        if case .itinerary = sidebarSelection { return true }
        return false
    }

    var currentItinerary: ItineraryRecord? {
        guard case .itinerary(let warehouseID, let itineraryID) = sidebarSelection else { return nil }
        return warehouses.first(where: { $0.id == warehouseID })?.itineraries.first(where: { $0.id == itineraryID })
    }

    private(set) var itineraryMapPins: [ItineraryMapPin] = []
    private(set) var itineraryRouteSegments: [ItineraryRoute.Segment] = []
    private(set) var itineraryFitCoordinates: [(latitude: Double, longitude: Double)] = []
    /// 地標或路線真的變了才加一。地圖只比這個數字，不用每次把上千個地標串成字串比對。
    private(set) var itineraryMapRevision = 0
    /// 在地圖上點地標選的，地圖已經看得到它，不必再移動鏡頭。
    @ObservationIgnored var itineraryMapSelectionFromMap = false
    @ObservationIgnored private var itineraryGuessCache: (key: Int, context: ItineraryGuessContext)?

    /// 一趟行程的推測位置只算一次。資料欄每次重畫都會問好幾次，不能每次重算整趟。
    private func itineraryGuessContext(itinerary: ItineraryRecord, warehouse: WarehouseRuntime) -> ItineraryGuessContext {
        var hasher = Hasher()
        hasher.combine(itinerary.id)
        hasher.combine(itinerary.memberIDs)
        hasher.combine(itinerary.gpxFilename)
        hasher.combine(warehouse.declinedRetouchIDs)
        if itinerary.source == .gpx {
            hasher.combine(warehouse.gpx.offsets)
            let track = ItineraryMapBuilder.fallbackGPX(itinerary: itinerary, warehouse: warehouse)
            hasher.combine(track?.points.count)
            hasher.combine(track?.points.first?.time)
            hasher.combine(track?.points.last?.time)
        }
        for id in itinerary.memberIDs {
            guard let footage = warehouse.footageByID[id] else { continue }
            hasher.combine(footage.status)
            hasher.combine(footage.latitude)
            hasher.combine(footage.longitude)
            hasher.combine(footage.altitude)
            hasher.combine(footage.capturedAtHasTimeZone)
            hasher.combine(footage.hasRetouchTag)
            hasher.combine(footage.captureMetadata.resolvedGPSSource?.rawValue)
            hasher.combine(footage.phash)
            hasher.combine(footage.capturedAt)
            hasher.combine(footage.capturedAtLocal)
            hasher.combine(footage.relativePath)
        }
        let key = hasher.finalize()
        if let cached = itineraryGuessCache, cached.key == key {
            return cached.context
        }
        let context = ItineraryMapBuilder.guessContext(itinerary: itinerary, warehouse: warehouse)
        itineraryGuessCache = (key, context)
        return context
    }

    private static func itineraryPinOrder(_ lhs: ItineraryMapPin, _ rhs: ItineraryMapPin) -> Bool {
        switch (lhs.capturedAt, rhs.capturedAt) {
        case let (left?, right?) where left != right:
            return left < right
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            return lhs.filename.localizedStandardCompare(rhs.filename) == .orderedAscending
        }
    }

    func refreshItineraryMapSnapshot() {
        guard case .itinerary(let warehouseID, let itineraryID) = sidebarSelection,
              let warehouse = warehouses.first(where: { $0.id == warehouseID }),
              let itinerary = warehouse.itineraries.first(where: { $0.id == itineraryID })
        else {
            if !itineraryMapPins.isEmpty {
                itineraryMapPins = []
                itineraryRouteSegments = []
                itineraryFitCoordinates = []
                itineraryMapRevision += 1
            }
            itineraryGuessCache = nil
            return
        }
        let pins = ItineraryMapBuilder.pins(
            itinerary: itinerary,
            warehouse: warehouse,
            preview: itineraryGapPreview,
            context: itineraryGuessContext(itinerary: itinerary, warehouse: warehouse)
        )
        guard pins != itineraryMapPins else { return }
        let path = pins.sorted(by: Self.itineraryPinOrder).map {
            ItineraryRoute.TimedPoint(latitude: $0.latitude, longitude: $0.longitude, time: $0.capturedAt)
        }
        itineraryMapPins = pins
        itineraryRouteSegments = ItineraryRoute.segments(connecting: path)
        itineraryFitCoordinates = ItineraryRoute.coordinatesForFit(from: path)
        itineraryMapRevision += 1
    }

    var showsItineraryLocationActions: Bool {
        guard currentItinerary != nil else { return false }
        return selectedFootage.contains { $0.mediaKind == .image || $0.mediaKind == .video }
    }

    var canConfirmItineraryLocation: Bool {
        guard let guess = itineraryActiveGuess else { return false }
        if guess.isGap {
            return itineraryGapPreview?.footageID == itineraryConfirmTargets.first?.id
        }
        return true
    }

    var isPreviewingItineraryGap: Bool {
        guard let preview = itineraryGapPreview,
              preview.footageID == itineraryConfirmTargets.first?.id
        else { return false }
        return true
    }

    var itineraryActiveGuess: ItineraryPlaceGuess? {
        itineraryConfirmTargets.compactMap { itineraryPlaceGuess(for: $0) }.first
    }

    var canPinItineraryLocation: Bool {
        showsItineraryLocationActions
    }

    private var itineraryConfirmTargets: [Footage] {
        guard let itinerary = currentItinerary else { return [] }
        let pending = Set(itinerary.pendingIDs)
        return selectedFootage.filter {
            pending.contains($0.id) && ($0.mediaKind == .image || $0.mediaKind == .video)
        }
    }

    private func gpxTargetWarehouse(id: UUID? = nil) -> WarehouseRuntime? {
        if let id, let warehouse = warehouses.first(where: { $0.id == id }), warehouse.isOnline {
            return warehouse
        }
        switch sidebarSelection {
        case .gpx(let warehouseID, _), .warehouse(let warehouseID), .warehouseFolder(let warehouseID, _), .itinerary(let warehouseID, _):
            if let warehouse = warehouses.first(where: { $0.id == warehouseID }), warehouse.isOnline {
                return warehouse
            }
        default:
            break
        }
        if let focused = focusedFootage,
           let warehouse = warehouses.first(where: { $0.id == focused.warehouseID }),
           warehouse.isOnline {
            return warehouse
        }
        let scopedIDs = Set(workFolders.map(\.warehouseID))
        let scoped = warehouses.filter { $0.isOnline && scopedIDs.contains($0.id) }
        if scoped.count == 1 { return scoped[0] }
        let online = warehouses.filter(\.isOnline)
        if online.count == 1 { return online[0] }
        return online.first
    }

    private func importGPX(
        url: URL,
        warehouse: WarehouseRuntime,
        folder: String = "",
        createItinerary: Bool = false
    ) {
        do {
            let data = try Data(contentsOf: url)
            _ = try GPXDocument.parse(data: data)
            let copied = try GPXOffsetStore.copyTrack(from: url, root: warehouse.preference.url)
            let filename = copied.lastPathComponent
            reloadFootage()
            if createItinerary {
                applyGPX(filename, toFolder: folder, warehouseID: warehouse.id, selectGPX: false)
                createGPXItinerary(warehouseID: warehouse.id, filename: filename, folder: folder)
            } else {
                sidebarSelection = .gpx(warehouse.id, filename)
                statusMessage = String(
                    format: String(localized: "gpx.imported"),
                    locale: .current,
                    (filename as NSString).deletingPathExtension
                )
            }
        } catch GPXParseError.empty {
            statusMessage = String(localized: "gpx.import.empty")
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func createTimelineItinerary(warehouseID: UUID, folder: String) {
        guard let warehouse = warehouses.first(where: { $0.id == warehouseID }), warehouse.isOnline else { return }
        let folderName = folder.isEmpty
            ? warehouse.preference.name
            : (folder as NSString).lastPathComponent
        let name = ItineraryBuilder.uniqueName(
            folderName,
            existing: warehouse.itineraries
        )
        guard let record = ItineraryBuilder.buildTimeline(
            name: name,
            folder: folder,
            footage: warehouse.footage,
            declinedRetouchIDs: warehouse.declinedRetouchIDs
        ) else {
            statusMessage = String(localized: "itinerary.timeline.noGPS")
            return
        }
        appendItinerary(record, warehouseID: warehouseID)
        sidebarSelection = .itinerary(warehouseID, record.id)
        statusMessage = String(
            format: String(localized: "itinerary.created"),
            locale: .current,
            record.name,
            record.memberIDs.count - record.pendingIDs.count,
            record.pendingIDs.count
        )
    }

    func beginRenameItinerary(warehouseID: UUID, itineraryID: UUID) {
        guard ItineraryOfflinePolicy.canRename(warehouseOnline: isWarehouseOnline(warehouseID)) else {
            showItineraryRefusal(warehouseID: warehouseID, \.editRefusedKey)
            return
        }
        guard let itinerary = warehouses.first(where: { $0.id == warehouseID })?.itineraries.first(where: { $0.id == itineraryID }) else {
            return
        }
        itineraryRenameDraft = itinerary.name
        itineraryRenamePrompt = ItineraryRenamePrompt(
            warehouseID: warehouseID,
            itineraryID: itineraryID,
            name: itinerary.name
        )
    }

    func confirmRenameItinerary() {
        guard let prompt = itineraryRenamePrompt else { return }
        let trimmed = itineraryRenameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        itineraryRenamePrompt = nil
        guard !trimmed.isEmpty else { return }
        guard ItineraryOfflinePolicy.canRename(warehouseOnline: isWarehouseOnline(prompt.warehouseID)) else {
            showItineraryRefusal(warehouseID: prompt.warehouseID, \.editRefusedKey)
            return
        }
        guard let index = warehouses.firstIndex(where: { $0.id == prompt.warehouseID }) else { return }
        var items = warehouses[index].itineraries
        guard let itemIndex = items.firstIndex(where: { $0.id == prompt.itineraryID }) else { return }
        let others = items.filter { $0.id != prompt.itineraryID }
        items[itemIndex].name = ItineraryBuilder.uniqueName(trimmed, existing: others)
        guard persistItineraries(items, warehouseID: prompt.warehouseID) else { return }
        statusMessage = String(localized: "itinerary.renamed")
    }

    func rememberItineraryMapRegion(_ region: FittedMapRegion) {
        guard region.isUsable else { return }
        itineraryMapRegionDraft = region
        itineraryMapRegionDraftID = currentItinerary?.id
    }

    /// 這趟行程還沒存起來的鏡頭位置。草稿是別趟的就不算。
    func itineraryMapRegionDraft(for itineraryID: UUID?) -> FittedMapRegion? {
        guard let itineraryID, itineraryMapRegionDraftID == itineraryID else { return nil }
        return itineraryMapRegionDraft
    }

    func persistItineraryMapRegion(warehouseID: UUID, itineraryID: UUID, region: FittedMapRegion? = nil) {
        // 草稿只存回它所屬的那一趟，別趟的草稿不能寫進來。
        let ownsDraft = itineraryMapRegionDraftID == itineraryID
        guard let region = region ?? (ownsDraft ? itineraryMapRegionDraft : nil), region.isUsable else { return }
        guard ItineraryOfflinePolicy.canPersistMapRegion(warehouseOnline: isWarehouseOnline(warehouseID)) else {
            if ownsDraft { itineraryMapRegionDraft = nil }
            return
        }
        guard let index = warehouses.firstIndex(where: { $0.id == warehouseID }) else { return }
        var items = warehouses[index].itineraries
        guard let itemIndex = items.firstIndex(where: { $0.id == itineraryID }) else { return }
        if items[itemIndex].savedMapRegion == region {
            if ownsDraft { itineraryMapRegionDraft = nil }
            return
        }
        items[itemIndex].savedMapRegion = region
        persistItineraries(items, warehouseID: warehouseID, rebuild: false)
        if ownsDraft { itineraryMapRegionDraft = nil }
    }

    func isWarehouseOnline(_ warehouseID: UUID) -> Bool {
        warehouses.first(where: { $0.id == warehouseID })?.isOnline ?? false
    }

    func canDeleteItinerary(warehouseID: UUID) -> Bool {
        ItineraryOfflinePolicy.canDelete(warehouseOnline: isWarehouseOnline(warehouseID))
    }

    func canRenameItinerary(warehouseID: UUID) -> Bool {
        ItineraryOfflinePolicy.canRename(warehouseOnline: isWarehouseOnline(warehouseID))
    }

    /// 側欄選著、倉庫也接著的行程。「倉庫」選單的「刪除行程…」和 ⌫ / ⌘⌫ 用。
    var selectedDeletableItinerary: (warehouseID: UUID, itineraryID: UUID)? {
        guard case .itinerary(let warehouseID, let itineraryID) = sidebarSelection,
              canDeleteItinerary(warehouseID: warehouseID),
              warehouses.first(where: { $0.id == warehouseID })?.itineraries.contains(where: { $0.id == itineraryID }) == true
        else { return nil }
        return (warehouseID, itineraryID)
    }

    /// 點了離線倉庫的行程。說清楚是哪顆碟沒接上。
    func explainOfflineItinerary(warehouseID: UUID) {
        guard let warehouse = warehouses.first(where: { $0.id == warehouseID }) else { return }
        let reason = itineraryUnavailableReason(warehouseID: warehouseID)
        // Released with ⏏: the disk is still there, so name the warehouse, not a disk that "isn't connected".
        let name = reason == .releasedInRollTag ? warehouse.preference.name : ItineraryOfflinePolicy.diskName(
            warehousePath: warehouse.preference.path,
            warehouseName: warehouse.preference.name,
            knownVolumeName: warehouseVolumes[warehouseID]?.name
        )
        showTemporaryStatus(String(format: String(localized: String.LocalizationValue(reason.openRefusedKey)), locale: .current, name))
    }

    func itineraryOfflineHelp(_ warehouse: WarehouseRuntime) -> String {
        if itineraryUnavailableReason(warehouseID: warehouse.id) == .releasedInRollTag {
            return String(localized: "itinerary.released.menu")
        }
        return String(format: String(localized: "itinerary.offline.help"), locale: .current, warehouse.preference.name)
    }

    /// 右鍵、選單或 ⌫ 都先到這裡：倉庫離線就說明，接著的話先問。
    func requestDeleteItinerary(warehouseID: UUID, itineraryID: UUID) {
        guard canDeleteItinerary(warehouseID: warehouseID) else {
            showItineraryRefusal(warehouseID: warehouseID, \.deleteRefusedKey)
            return
        }
        guard let itinerary = warehouses.first(where: { $0.id == warehouseID })?.itineraries.first(where: { $0.id == itineraryID }) else {
            return
        }
        pendingItineraryDelete = ItineraryDeletePrompt(warehouseID: warehouseID, itineraryID: itineraryID, name: itinerary.name)
    }

    func requestDeleteSelectedItinerary() {
        guard case .itinerary(let warehouseID, let itineraryID) = sidebarSelection else { return }
        requestDeleteItinerary(warehouseID: warehouseID, itineraryID: itineraryID)
    }

    func confirmPendingItineraryDelete() {
        guard let pending = pendingItineraryDelete else { return }
        pendingItineraryDelete = nil
        deleteItinerary(warehouseID: pending.warehouseID, itineraryID: pending.itineraryID)
    }

    func cancelPendingItineraryDelete() {
        pendingItineraryDelete = nil
    }

    func itineraryDeleteTitle(_ prompt: ItineraryDeletePrompt) -> String {
        String(format: String(localized: "itinerary.delete.confirmTitle"), locale: .current, prompt.name)
    }

    /// 只拿掉 itineraries.json 裡這一筆。照片、影片、匯入的 GPX、資料庫裡已寫入的位置都不動。
    @discardableResult
    func deleteItinerary(warehouseID: UUID, itineraryID: UUID) -> Bool {
        guard canDeleteItinerary(warehouseID: warehouseID) else {
            showItineraryRefusal(warehouseID: warehouseID, \.deleteRefusedKey)
            return false
        }
        guard let index = warehouses.firstIndex(where: { $0.id == warehouseID }) else { return false }
        var items = warehouses[index].itineraries
        guard let record = items.first(where: { $0.id == itineraryID }) else { return false }
        items.removeAll { $0.id == itineraryID }
        // 草稿是這一趟的就丟掉，離開時才不會把它寫回去。
        if itineraryMapRegionDraftID == itineraryID {
            itineraryMapRegionDraft = nil
        }
        if itineraryRenamePrompt?.itineraryID == itineraryID {
            itineraryRenamePrompt = nil
        }
        guard persistItineraries(items, warehouseID: warehouseID, failureFormat: "itinerary.delete.failed", name: record.name) else {
            return false
        }
        if case .itinerary(let selectedWarehouse, let selectedID) = sidebarSelection,
           selectedWarehouse == warehouseID, selectedID == itineraryID {
            sidebarSelection = .warehouse(warehouseID)
        }
        statusMessage = String(format: String(localized: "itinerary.deletedNamed"), locale: .current, record.name)
        return true
    }

    func itineraryDisplayName(warehouseID: UUID, itineraryID: UUID) -> String {
        warehouses.first(where: { $0.id == warehouseID })?.itineraries.first(where: { $0.id == itineraryID })?.name
            ?? String(localized: "itinerary.untitled")
    }

    func itineraryRowTitle(warehouse: WarehouseRuntime, itinerary: ItineraryRecord) -> String {
        let named = warehouses.filter { !$0.itineraries.isEmpty }
        if named.count > 1 {
            return "\(warehouse.preference.name) / \(itinerary.name)"
        }
        return itinerary.name
    }

    func selectItineraryPin(_ id: UUID) {
        itineraryMapSelectionFromMap = focusedFootageID != id
        selectedIDs = [id]
        focusedFootageID = id
        presentFocusedMedia()
    }

    /// 下方清單（媒體區）要捲到哪一支、並接手鍵盤。清單自己看這個 token。
    var gridRevealRequest: GridRevealRequest?

    /// 在地圖上雙擊照片／影片：選起來（地圖不動），清單捲到它並把鍵盤交給清單。
    /// 被搜尋或篩選藏起來的就提示，選取留著，不清搜尋。
    func revealFootageInGrid(_ id: UUID) {
        selectItineraryPin(id)
        switch GridRevealPolicy.decide(id: id, visibleIDs: visibleResults.map(\.id)) {
        case .reveal:
            libraryGridFocused = true
            libraryGridClickedLast = true
            selectionAnchorID = id
            gridRevealRequest = GridRevealRequest(footageID: id)
        case .hiddenByFilter:
            statusMessage = String(localized: "itinerary.reveal.hidden")
        }
    }

    func confirmItineraryLocation() {
        if let preview = itineraryGapPreview, itineraryActiveGuess?.isGap == true {
            confirmItineraryGapStay(preview.relation)
            return
        }
        writeItineraryGuesses(itineraryConfirmTargets.compactMap { footage in
            itineraryPlaceGuess(for: footage).map { (footage, $0.point) }
        })
    }

    func previewItineraryGapStay(_ relation: ItineraryGuessRelation) {
        guard let footage = itineraryConfirmTargets.first,
              let guess = itineraryPlaceGuess(for: footage),
              let stay = guess.stay(for: relation)
        else { return }
        itineraryGapPreview = ItineraryGapPreview(footageID: footage.id, relation: relation)
        isPinningItineraryLocation = false
        refreshItineraryMapSnapshot()
        itineraryMapFocusRegion = ItineraryMapCamera.region(focusing: (stay.latitude, stay.longitude))
        itineraryMapFocusToken = UUID()
    }

    func confirmItineraryGapStay(_ relation: ItineraryGuessRelation) {
        let targets = itineraryConfirmTargets
        var writes: [(Footage, GPXPoint)] = []
        for footage in targets {
            guard let guess = itineraryPlaceGuess(for: footage),
                  let stay = guess.stay(for: relation)
            else { continue }
            writes.append((footage, stay.point(at: guess.point.time)))
        }
        itineraryGapPreview = nil
        writeItineraryGuesses(writes)
    }

    func declineItineraryLocation() {
        if itineraryGapPreview != nil {
            itineraryGapPreview = nil
            isPinningItineraryLocation = false
            refreshItineraryMapSnapshot()
            return
        }
        let ids = Set(itineraryConfirmTargets.map(\.id))
        guard !ids.isEmpty else { return }
        removePending(ids: ids)
        isPinningItineraryLocation = false
        statusMessage = String(localized: "itinerary.declined")
    }

    func skipItineraryLocation() {
        itineraryGapPreview = nil
        let ids = Set(itineraryConfirmTargets.map(\.id))
        guard !ids.isEmpty else { return }
        removePending(ids: ids)
        isPinningItineraryLocation = false
        statusMessage = String(localized: "itinerary.declined")
    }

    func beginPinningItineraryLocation() {
        guard canPinItineraryLocation else { return }
        itineraryGapPreview = nil
        isPinningItineraryLocation.toggle()
        refreshItineraryMapSnapshot()
    }

    func placeItineraryLocation(latitude: Double, longitude: Double) {
        let targets = selectedFootage.filter { $0.mediaKind == .image || $0.mediaKind == .video }
        guard !targets.isEmpty else { return }
        var retouchIDs: [UUID] = []
        for footage in targets {
            let guess = itineraryPlaceGuess(for: footage)
            writeFootageGPS(
                footage,
                latitude: latitude,
                longitude: longitude,
                altitude: nil,
                source: .user,
                original: guess?.relation == .editedCopy ? editedOriginal(for: guess) : nil
            )
            if guess?.relation == .editedCopy {
                retouchIDs.append(footage.id)
            }
        }
        itineraryGapPreview = nil
        addTags([TagAssignment.retouch], to: retouchIDs)
        addMembers(ids: Set(targets.map(\.id)))
        removePending(ids: Set(targets.map(\.id)))
        isPinningItineraryLocation = false
        statusMessage = String(localized: retouchIDs.isEmpty ? "itinerary.placed" : "itinerary.editedConfirmed")
    }

    private func createGPXItinerary(warehouseID: UUID, filename: String, folder: String) {
        guard let warehouse = warehouses.first(where: { $0.id == warehouseID }),
              let imported = warehouse.gpx.track(named: filename)
        else { return }
        let record = ItineraryBuilder.buildGPX(
            name: ItineraryBuilder.uniqueName(imported.displayName, existing: warehouse.itineraries),
            folder: folder,
            filename: filename,
            footage: warehouse.footage,
            track: imported.track,
            assignments: warehouse.gpx.assignments,
            offsets: warehouse.gpx.offsets,
            declinedRetouchIDs: warehouse.declinedRetouchIDs
        )
        appendItinerary(record, warehouseID: warehouseID)
        sidebarSelection = .itinerary(warehouseID, record.id)
        let placed = record.memberIDs.count - record.pendingIDs.count
        statusMessage = String(
            format: String(localized: "itinerary.imported"),
            locale: .current,
            record.name,
            placed
        )
    }

    func itineraryPlaceGuess(for footage: Footage) -> ItineraryPlaceGuess? {
        guard case .itinerary(let warehouseID, let itineraryID) = sidebarSelection,
              let warehouse = warehouses.first(where: { $0.id == warehouseID }),
              let itinerary = warehouse.itineraries.first(where: { $0.id == itineraryID })
        else { return nil }
        return itineraryGuessContext(itinerary: itinerary, warehouse: warehouse).guess(for: footage)
    }

    private func writeItineraryGuesses(_ writes: [(Footage, GPXPoint)]) {
        guard !writes.isEmpty else { return }
        var retouchIDs: [UUID] = []
        for (footage, point) in writes {
            let guess = itineraryPlaceGuess(for: footage)
            writeFootageGPS(
                footage,
                latitude: point.latitude,
                longitude: point.longitude,
                altitude: point.altitude,
                // 不用舊的 .itinerary：開倉庫時會被當成亂猜的清掉，確認過的位置就沒了。
                source: .itineraryConfirmed,
                original: editedOriginal(for: guess)
            )
            if guess?.relation == .editedCopy {
                retouchIDs.append(footage.id)
            }
        }
        addTags([TagAssignment.retouch], to: retouchIDs)
        removePending(ids: Set(writes.map(\.0.id)))
        isPinningItineraryLocation = false
        statusMessage = String(localized: retouchIDs.isEmpty ? "itinerary.confirmed" : "itinerary.editedConfirmed")
    }

    func rememberPhash(id: UUID, warehouseID: UUID, hash: String) {
        let bits = hash.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bits.isEmpty else { return }
        guard let warehouseIndex = warehouses.firstIndex(where: { $0.id == warehouseID }) else { return }
        var list = warehouses[warehouseIndex].footage
        guard let footageIndex = list.firstIndex(where: { $0.id == id }) else { return }
        guard list[footageIndex].phash == nil || list[footageIndex].phash?.isEmpty == true else { return }
        list[footageIndex].phash = bits
        warehouses[warehouseIndex] = warehouses[warehouseIndex].updating(footage: list)
        let footage = list[footageIndex]
        try? databases[warehouseID]?.updateAnalysis(
            id: id,
            phash: bits,
            duration: footage.duration,
            width: footage.width,
            height: footage.height
        )
    }

    private func editedOriginal(for guess: ItineraryPlaceGuess?) -> Footage? {
        guard guess?.relation == .editedCopy, let id = guess?.editedFromID else { return nil }
        return footage(id: id)
    }

    private func writeFootageGPS(
        _ footage: Footage,
        latitude: Double,
        longitude: Double,
        altitude: Double?,
        source: GPSSource,
        original: Footage? = nil
    ) {
        guard let warehouse = warehouses.first(where: { $0.id == footage.warehouseID }), warehouse.isOnline else { return }
        var capture = footage.captureMetadata
        guard MediaMetadata.isUsableGPS(latitude: latitude, longitude: longitude) else { return }
        capture.latitude = latitude
        capture.longitude = longitude
        capture.altitude = altitude
        capture.gpsSource = source
        if let original {
            capture = ItineraryBuilder.applyingOriginalCapture(original, to: capture)
        }
        do {
            let db = try openDatabase(for: warehouse.preference)
            try db.updateCaptureMetadata(id: footage.id, capture: capture)
            var updated = footage
            updated.captureMetadata = capture
            updated.updatedAt = Date()
            upsertFootage(updated)
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private func appendItinerary(_ record: ItineraryRecord, warehouseID: UUID) {
        guard let index = warehouses.firstIndex(where: { $0.id == warehouseID }) else { return }
        var items = warehouses[index].itineraries
        items.append(record)
        persistItineraries(items, warehouseID: warehouseID)
    }

    private func addMembers(ids: Set<UUID>) {
        mutateCurrentItinerary { record in
            var members = record.memberIDs
            for id in ids where !members.contains(id) {
                members.append(id)
            }
            record.memberIDs = members
        }
    }

    private func removePending(ids: Set<UUID>) {
        mutateCurrentItinerary { record in
            record.pendingIDs.removeAll { ids.contains($0) }
        }
    }

    private func mutateCurrentItinerary(_ mutate: (inout ItineraryRecord) -> Void) {
        guard case .itinerary(let warehouseID, let itineraryID) = sidebarSelection,
              let index = warehouses.firstIndex(where: { $0.id == warehouseID })
        else { return }
        var items = warehouses[index].itineraries
        guard let itemIndex = items.firstIndex(where: { $0.id == itineraryID }) else { return }
        mutate(&items[itemIndex])
        persistItineraries(items, warehouseID: warehouseID)
    }

    /// 寫回 itineraries.json。倉庫離線不寫：拔掉的資料夾會被 createDirectory 重建，倉庫就被誤認成接上了。
    @discardableResult
    private func persistItineraries(
        _ items: [ItineraryRecord],
        warehouseID: UUID,
        rebuild: Bool = true,
        failureFormat: String = "itinerary.save.failed",
        name: String? = nil
    ) -> Bool {
        guard let index = warehouses.firstIndex(where: { $0.id == warehouseID }) else { return false }
        let warehouse = warehouses[index]
        guard warehouse.isOnline else {
            showItineraryRefusal(warehouseID: warehouseID, \.editRefusedKey)
            return false
        }
        do {
            try ItineraryStore.save(items, root: warehouse.preference.url)
            warehouses[index] = warehouse.updating(itineraries: items)
            if rebuild {
                rebuildVisibleResults()
                refreshItineraryMapSnapshot()
            }
            return true
        } catch {
            let reason = error.localizedDescription
            if let name {
                statusMessage = String(format: String(localized: String.LocalizationValue(failureFormat)), locale: .current, name, reason)
            } else {
                statusMessage = String(format: String(localized: String.LocalizationValue(failureFormat)), locale: .current, reason)
            }
            return false
        }
    }

    var populatedTagCategories: [BrowsableTagCategory] {
        let footage = warehouses.filter(\.isOnline).flatMap(\.footage)
        return FootageFilter.populatedCategories(
            from: footage,
            catalog: catalog,
            locale: localeID,
            customTitle: String(localized: "tags.customCategory")
        )
    }

    var warehouseCustomTags: [TagAssignment] {
        TagAssignment.uniqued(warehouses.flatMap(\.footage).flatMap(\.tags).filter(\.isCustom))
    }

    var knownCustomTags: [TagAssignment] {
        TagAssignment.recentUsed(warehouseCustomTags, recentValues: preference.recentCustomTags)
    }

    var hasAITaggingRoute: Bool {
        preference.ai.taggingRoute() != nil
    }

    var showsAITagging: Bool {
        hasAITaggingRoute && selectedFootage.contains(where: \.canAITag)
    }

    var canTagWithAI: Bool {
        showsAITagging && canStartSilentAI
    }

    var canStartSilentAI: Bool {
        hasAITaggingRoute && !isBusy && !pendingAIConfirmation
    }

    var showsAIStopButton: Bool {
        clipRun != nil || isBusy && scanProgress?.phase == .tagging && AITaggingStop.offersStop(total: scanProgress?.total ?? 0)
    }

    var canStopAITagging: Bool {
        showsAIStopButton && !aiStopRequested
    }

    var scopedUntaggedAITaggableIDs: [UUID] {
        FootageFilter.aiTaggableIDs(
            warehouses: warehouses,
            selection: .collection(.untagged),
            folderScopes: workFolders
        )
    }

    var canBatchAITagUntagged: Bool {
        canStartSilentAI && !scopedUntaggedAITaggableIDs.isEmpty
    }

    func showsSilentAITagMenu(for footage: Footage) -> Bool {
        guard hasAITaggingRoute, footage.status != .missing else { return false }
        if selectedIDs.contains(footage.id) {
            return selectedFootage.contains(where: \.canAITag)
        }
        return footage.canAITag
    }

    func addTags(_ tags: [TagAssignment]) {
        addTags(tags, to: selectedFootage.map(\.id))
    }

    func addTags(_ tags: [TagAssignment], to ids: [UUID]) {
        let uniqueIDs = Array(Set(ids))
        guard !tags.isEmpty, !uniqueIDs.isEmpty else { return }
        let expanded = expandTags(tags, includeEnglishKeywords: localeID != "en")
        let grouped = Dictionary(grouping: uniqueIDs.compactMap { footage(id: $0) }, by: \.warehouseID)
        do {
            for (warehouseID, items) in grouped {
                guard let db = databases[warehouseID] else { continue }
                try db.addTags(expanded, to: items.map(\.id))
            }
            reloadFootage()
            rememberRecentCustomTags(expanded.filter(\.isCustom).map(\.value))
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func tagSelectedWithAI() {
        Task { await tagWithAI(ids: selectedFootage.map(\.id), requireConfirmation: true) }
    }

    func tagUntaggedWithAI() {
        Task { await tagWithAI(ids: scopedUntaggedAITaggableIDs, requireConfirmation: false) }
    }

    func tagGridSelectionWithAI(clicked id: UUID) {
        let ids = FootageFilter.silentAITargetIDs(clicked: id, selectedIDs: selectedIDs)
        Task { await tagWithAI(ids: ids, requireConfirmation: false) }
    }

    func tagWithAI(
        ids: [UUID],
        requireConfirmation: Bool = true,
        overrideScheme: LocalAIScheme? = nil,
        skipLocalAI: Bool = false
    ) async {
        guard !ids.isEmpty, !isBusy, !pendingAIConfirmation else { return }

        if !skipLocalAI && preference.ai.localAIEnabled {
            let activeScheme = overrideScheme ?? preference.ai.localAIScheme
            refreshLocalAIModels()
            if activeScheme != .appleVision, activeModelsMove != nil {
                showTemporaryStatus(String(localized: "models.move.tagLater"))
                return
            }
            if !localAIModels.isInstalled(activeScheme) {
                missingLocalModelPrompt = MissingLocalModelPrompt(
                    scheme: activeScheme,
                    targetIDs: ids,
                    requireConfirmation: requireConfirmation
                )
                return
            }
            if activeScheme.isQwen {
                planClipTagging(ids: ids, scheme: activeScheme)
                return
            }
        }

        let routes = preference.ai.taggingRoutes(overrideLocalScheme: overrideScheme, skipLocalAI: skipLocalAI)
        guard !routes.isEmpty else {
            showTemporaryStatus(String(localized: "ai.missingKey"))
            return
        }

        isBusy = true
        aiStopRequested = false
        aiTaggingFootageIDs = Set(ids)
        defer {
            isBusy = false
            aiStopRequested = false
            aiTaggingFootageIDs = []
            if scanProgress?.phase == .tagging {
                scanProgress = nil
            }
        }

        let customValues = Set(warehouseCustomTags.map(\.value))
        let blockedCustomKeys = AITagSuggester.blockedCustomKeys(
            customValues: warehouseCustomTags.map(\.value),
            glossary: preference.glossary
        )
        let catalogPayload = AITagSuggester.catalogPayload(
            catalog: catalog,
            locale: localeID,
            customValues: []
        )
        let items = warehouses.flatMap(\.footage).filter { ids.contains($0.id) }
        var tagged = 0
        var failed = 0
        var skipped = 0
        var lastError = ""
        var stopped = false
        var lastResult = ""
        pendingAINovelTags = [:]
        pendingAIBeforeKeys = [:]
        let batch = AIBatch(model: routes.first?.model ?? "")
        pendingAIBatch = batch

        for (index, footage) in items.enumerated() {
            if shouldStopAITagging {
                stopped = true
                break
            }
            publishAIProgress(
                footage: footage,
                index: index,
                total: items.count,
                provider: routes.first?.provider,
                lastResult: lastResult
            )

            guard footage.canAITag else {
                skipped += 1
                lastResult = AITaggingProgressCopy.skipped(footage.filename)
                continue
            }

            guard let warehouse = warehouses.first(where: { $0.id == footage.warehouseID }),
                  warehouse.isOnline
            else {
                failed += 1
                lastResult = AITaggingProgressCopy.failed(footage.filename, provider: nil)
                continue
            }

            let url = footage.absoluteURL(warehouseRoot: warehouse.preference.url)
            let live = await MediaMetadata.read(
                url: url,
                skipImplausibleHeader: preference.ai.skipImplausibleCaptureDates
            )
            if shouldStopAITagging {
                stopped = true
                break
            }
            let place = await resolvedPlace(stored: footage.captureMetadata, live: live)
            if shouldStopAITagging {
                stopped = true
                break
            }
            let gpsTags = expandTags(
                PathTagMatcher.geocodeAssignments(place, catalog: catalog),
                includeEnglishKeywords: true
            )
            let frames = await FrameExtractor.jpegStills(url: url)
            if shouldStopAITagging {
                stopped = true
                break
            }
            if frames.isEmpty {
                if !gpsTags.isEmpty, databases[footage.warehouseID] != nil {
                    try? addPlaceTags(gpsTags, to: footage)
                    tagged += 1
                    lastResult = AITaggingProgressCopy.succeeded(footage.filename, provider: nil)
                } else {
                    skipped += 1
                    lastError = String(localized: "ai.noFrames")
                    lastResult = AITaggingProgressCopy.skipped(footage.filename)
                }
                continue
            }

            do {
                let vision = await VisionFrameAnalyzer.observe(frames: frames)
                let context = AITagSuggester.contextPayload(
                    footage: footage,
                    warehouseName: warehouse.preference.name,
                    live: live,
                    place: place,
                    vision: vision
                )
                let (payload, provider) = try await suggestWithFallback(
                    routes: routes,
                    frames: frames,
                    catalog: catalogPayload,
                    context: context,
                    examples: AITaggingExample.strippingBlockedCustoms(
                        preference.ai.examples,
                        blockedCustomKeys: blockedCustomKeys
                    ),
                    onRoute: { provider in
                        self.publishAIProgress(
                            footage: footage,
                            index: index,
                            total: items.count,
                            provider: provider,
                            lastResult: lastResult
                        )
                    }
                )
                let (pathTags, staleFolderTags) = pathTags(
                    for: footage, in: warehouse, blockedCustomKeys: blockedCustomKeys
                )
                let aiTags = AITagSuggester.assignments(
                    from: payload,
                    catalog: catalog,
                    customValues: customValues,
                    blockedCustomKeys: blockedCustomKeys,
                    vision: vision
                )
                let incoming = TagAssignment.uniqued(pathTags + aiTags)
                let expanded = TagAssignment.uniqued(
                    gpsTags + AITagSuggester.finalize(
                        expandTags(incoming, includeEnglishKeywords: true),
                        blockedCustomKeys: blockedCustomKeys,
                        vision: vision
                    )
                )
                if let db = databases[footage.warehouseID] {
                    let before = Set(footage.tags.filter { $0.source != "ai" }.map(\.identityKey))
                    // Not part of the batch: a place name looked up from GPS stays when the pass is cancelled.
                    try addPlaceTags(gpsTags, to: footage)
                    try db.applyAIResult(expanded, removing: staleFolderTags, to: footage.id, batch: batch)
                    pendingAIBeforeKeys[footage.id] = Set(footage.tags.map(\.identityKey))
                    let gpsKeys = Set(gpsTags.map(\.identityKey))
                    let novel = expanded.filter { !before.contains($0.identityKey) && !gpsKeys.contains($0.identityKey) }
                    if !novel.isEmpty { pendingAINovelTags[footage.id] = novel }
                }
                tagged += 1
                lastResult = AITaggingProgressCopy.succeeded(footage.filename, provider: provider)
            } catch {
                if AITaggingStop.isCancellation(error) || shouldStopAITagging {
                    stopped = true
                    break
                }
                if case LocalModelsError.diskMissing = error {
                    // Every other file would fail the same way.
                    stopped = true
                    lastResult = error.localizedDescription
                    refreshLocalAIModels()
                    break
                }
                try? addPlaceTags(gpsTags, to: footage)
                failed += 1
                lastError = error.localizedDescription
                lastResult = AITaggingProgressCopy.failed(
                    footage.filename,
                    provider: routes.last?.provider
                )
            }
        }

        reloadFootage()
        let remaining = max(0, items.count - tagged - skipped - failed)
        var toast = aiStatusMessage(
            total: items.count,
            tagged: tagged,
            skipped: skipped,
            failed: failed,
            remaining: remaining,
            stopped: stopped,
            lastError: lastError
        )
        if !lastResult.isEmpty, !toast.contains(lastResult) {
            toast += "\n" + lastResult
        }
        showTemporaryStatus(toast)
        if tagged > 0, requireConfirmation, !stopped, !pendingAINovelTags.isEmpty {
            pendingAIConfirmation = true
        } else {
            pendingAINovelTags = [:]
            pendingAIBeforeKeys = [:]
            pendingAIBatch = nil
        }
    }

    /// Leaves alone what the user already typed.
    private func addPlaceTags(_ tags: [TagAssignment], to footage: Footage) throws {
        let typed = Set(footage.tags.filter { $0.source == "user" }.map(\.identityKey))
        try databases[footage.warehouseID]?.addTags(tags.filter { !typed.contains($0.identityKey) }, to: [footage.id])
    }

    /// Tags the folder names stand for, and earlier ones that no longer hold.
    func pathTags(
        for footage: Footage, in warehouse: WarehouseRuntime, blockedCustomKeys: Set<String>
    ) -> (tags: [TagAssignment], stale: [TagAssignment]) {
        let customs = warehouse.footage.flatMap(\.tags).filter(\.isCustom)
        let userCustomKeys = Set(
            customs.filter { $0.source == "user" }.map { KeywordGlossary.lookupKey($0.value) }.filter { !$0.isEmpty }
        )
        let tags = PathTagMatcher.assignments(
            relativePath: footage.relativePath,
            catalog: catalog,
            customValues: PathTagMatcher.inheritableCustoms(
                customs.map(\.value),
                relativePath: footage.relativePath,
                userCustomKeys: userCustomKeys
            ),
            blockedCustomKeys: blockedCustomKeys
        )
        let stale = PathTagMatcher.staleFolderNameTags(
            footage.tags,
            relativePath: footage.relativePath,
            userCustomKeys: userCustomKeys
        )
        return (tags, stale)
    }

    func stopAITagging() {
        guard showsAIStopButton else { return }
        aiStopRequested = true
        aiTags.cancelInFlightSuggest()
        clipTask?.cancel()
    }

    var shouldStopAITagging: Bool {
        aiStopRequested || Task.isCancelled
    }

    func confirmAITagging() {
        recordAITaggingExamples()
        pendingAIConfirmation = false
        pendingAINovelTags = [:]
        pendingAIBeforeKeys = [:]
        pendingAIBatch = nil
        statusMessage = ""
    }

    func cancelAITagging() {
        guard pendingAIConfirmation else { return }
        let batch = pendingAIBatch
        pendingAIConfirmation = false
        pendingAINovelTags = [:]
        pendingAIBeforeKeys = [:]
        pendingAIBatch = nil
        if let batch {
            for db in databases.values { _ = try? db.undoAIBatch(batch.id) }
        }
        reloadFootage()
        showTemporaryStatus(String(localized: "ai.cancelled"))
        if playback.isFullscreen {
            playback.exitFullscreen()
        }
    }

    private func aiStatusMessage(
        total: Int,
        tagged: Int,
        skipped: Int,
        failed: Int,
        remaining: Int,
        stopped: Bool,
        lastError: String
    ) -> String {
        if stopped {
            if skipped == 0, failed == 0 {
                return String(format: String(localized: "ai.stopped"), locale: .current, tagged, remaining)
            }
            return String(
                format: String(localized: "ai.stoppedDetail"),
                locale: .current,
                tagged,
                skipped,
                failed,
                remaining
            )
        }
        if total == 1 {
            if tagged == 1 { return String(localized: "ai.doneOne") }
            if skipped == 1 {
                return lastError.isEmpty ? String(localized: "ai.skipped") : lastError
            }
            return lastError.isEmpty ? String(localized: "ai.failed") : lastError
        }
        if skipped == 0 {
            return String(format: String(localized: "ai.done"), locale: .current, tagged, failed)
        }
        return String(format: String(localized: "ai.doneSkipped"), locale: .current, tagged, skipped, failed)
    }

    private func recordAITaggingExamples() {
        var fresh: [AITaggingExample] = []
        for (id, proposed) in pendingAINovelTags {
            guard let footage = footage(id: id) else { continue }
            let before = pendingAIBeforeKeys[id] ?? []
            let kept = footage.tags.filter { !before.contains($0.identityKey) }
            if let example = AITaggingExample.make(ai: proposed, kept: kept) {
                fresh.append(example)
            }
        }
        guard !fresh.isEmpty else { return }
        preference.ai.examples = AITaggingExample.recording(preference.ai.examples, inserting: fresh)
        persistPreference()
    }

    func resolvedPlace(stored: MediaMetadataSnapshot, live: MediaMetadataSnapshot) async -> String? {
        let latitude = stored.latitude ?? live.latitude
        let longitude = stored.longitude ?? live.longitude
        guard let latitude, let longitude else { return nil }
        return await placeLookup.placeName(latitude: latitude, longitude: longitude)
    }

    func publishAIProgress(
        footage: Footage,
        index: Int,
        total: Int,
        provider: AIProvider?,
        lastResult: String
    ) {
        let warehouseName = warehouses.first(where: { $0.id == footage.warehouseID })?.preference.name
            ?? String(localized: "ai.tag")
        publishProgress(
            ScanProgress(
                warehouseName: warehouseName,
                warehouseID: footage.warehouseID,
                phase: .tagging,
                currentFile: footage.filename,
                completed: index,
                total: total,
                currentProvider: provider.map(AITaggingProgressCopy.providerTitle) ?? "",
                currentProviderID: provider?.rawValue ?? "",
                lastFileResult: lastResult
            ),
            force: true
        )
    }

    private func suggestWithFallback(
        routes: [AITaggingRoute],
        frames: [Data],
        catalog: [String: Any],
        context: [String: Any],
        examples: [AITaggingExample],
        onRoute: ((AIProvider) -> Void)? = nil
    ) async throws -> ([String: Any], AIProvider) {
        var lastError: Error = AITagError.requestFailed(String(localized: "ai.error.requestFailed"))
        for route in routes {
            onRoute?(route.provider)
            do {
                let payload = try await aiTags.suggestTags(
                    provider: route.provider,
                    apiKey: route.apiKey,
                    model: route.model,
                    frames: frames,
                    catalog: catalog,
                    context: context,
                    examples: examples,
                    tagCatalog: self.catalog
                )
                return (payload, route.provider)
            } catch {
                if AITaggingStop.isCancellation(error) {
                    throw error
                }
                // The models disk was unplugged: say so, rather than quietly sending frames to the cloud.
                if case LocalModelsError.diskMissing = error {
                    throw error
                }
                lastError = error
            }
        }
        throw lastError
    }

    @discardableResult
    func addCustomTags(from raw: String) -> Bool {
        let tags = TagAssignment.customs(from: raw)
        guard !tags.isEmpty else { return false }
        addTags(tags)
        return true
    }

    func removeTags(_ tags: [TagAssignment]) {
        let expanded = expandTags(tags, includeEnglishKeywords: true)
        applyToSelection { db, ids in
            try db.removeTags(expanded, from: ids)
        }
    }

    func expandTags(_ tags: [TagAssignment], includeEnglishKeywords: Bool) -> [TagAssignment] {
        StockKeywordExpander.expand(
            tags,
            catalog: catalog,
            includeEnglishKeywords: includeEnglishKeywords,
            glossary: preference.glossary
        )
    }

    func updateNotes(_ notes: String, for id: UUID) {
        guard let db = database(forFootage: id) else { return }
        try? db.updateNotes(id: id, notes: notes)
        reloadFootage()
    }

    func resolveDuplicates(
        group: DuplicateGroup,
        warehouseID: UUID,
        keeperID: UUID,
        unionTags: Bool,
        keepSeparate: Bool,
        deleteOthers: Bool = false
    ) {
        guard let db = databases[warehouseID], let warehouse = warehouses.first(where: { $0.id == warehouseID }),
              warehouse.isOnline
        else { return }
        let members = group.memberIDs.compactMap { warehouse.footageByID[$0] }
        let others = members.filter { $0.id != keeperID }
        do {
            if keepSeparate {
                try db.setResolution(groupID: group.id, resolution: .keepSeparate)
                patchWarehouse(warehouseID, groupID: group.id, resolution: .keepSeparate)
            } else {
                try db.mergeMetadata(keeperID: keeperID, from: others, unionTags: unionTags)
                if deleteOthers {
                    suppressVolumeReconcileUntil = Date().addingTimeInterval(5)
                    discardedFootageIDs.formUnion(others.map(\.id))
                    var failed: [String] = []
                    var removed = Set<UUID>()
                    for other in others {
                        let url = other.absoluteURL(warehouseRoot: warehouse.preference.url)
                        do {
                            if FileManager.default.fileExists(atPath: url.path) {
                                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                            }
                            try db.removeFootage(id: other.id)
                            removed.insert(other.id)
                        } catch {
                            failed.append(other.filename)
                            discardedFootageIDs.remove(other.id)
                        }
                    }
                    if !failed.isEmpty {
                        statusMessage = String(
                            format: String(localized: "duplicates.deleteFailed"),
                            locale: .current,
                            failed.joined(separator: "、")
                        )
                    }
                    try db.deleteDuplicateGroup(id: group.id)
                    patchWarehouse(
                        warehouseID,
                        removing: removed,
                        groupID: group.id,
                        dropGroup: true
                    )
                } else {
                    try db.setResolution(groupID: group.id, resolution: .merged)
                    patchWarehouse(warehouseID, groupID: group.id, resolution: .merged)
                }
            }
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func keepAllDuplicateGroups(_ items: [ResolvedDuplicateGroup]) {
        let listed = items.filter { DuplicateIndex.listed($0.id, in: scopedDuplicateGroups) != nil }
        let grouped = Dictionary(grouping: listed, by: \.warehouseID)
        for (warehouseID, list) in grouped {
            guard let db = databases[warehouseID],
                  warehouses.first(where: { $0.id == warehouseID })?.isOnline == true
            else { continue }
            for item in list {
                try? db.setResolution(groupID: item.group.id, resolution: .keepSeparate)
            }
            patchWarehouse(warehouseID, groupIDs: Set(list.map(\.id)), resolution: .keepSeparate)
        }
    }

    private func patchWarehouse(
        _ warehouseID: UUID,
        removing removedIDs: Set<UUID> = [],
        groupID: UUID? = nil,
        groupIDs: Set<UUID> = [],
        resolution: DuplicateResolution? = nil,
        dropGroup: Bool = false
    ) {
        guard let index = warehouses.firstIndex(where: { $0.id == warehouseID }) else { return }
        let current = warehouses[index]
        var footage = current.footage
        var groups = current.groups
        if !removedIDs.isEmpty {
            footage.removeAll { removedIDs.contains($0.id) }
        }
        if dropGroup, let groupID {
            groups.removeAll { $0.id == groupID }
        } else if let resolution {
            let ids = groupID.map { Set([$0]) } ?? groupIDs
            for i in groups.indices where ids.contains(groups[i].id) {
                groups[i].resolution = resolution
            }
        }
        warehouses[index] = current.updating(footage: footage, groups: groups)
        rebuildVisibleResults()
    }

    func trimSelected(start: Double, end: Double, destination: URL) async {
        let id = trimSession?.footageID ?? focusedFootage?.id
        guard let id else { return }
        await exportTrim(footageID: id, start: start, end: end, destination: destination)
    }

    @discardableResult
    func exportTrim(
        footageID: UUID,
        start: Double,
        end: Double,
        destination: URL
    ) async -> Bool {
        guard let footage = footage(id: footageID) else { return false }
        guard let warehouse = warehouses.first(where: { $0.id == footage.warehouseID }), warehouse.isOnline else { return false }
        let root = warehouse.preference.url
        let source = footage.absoluteURL(warehouseRoot: root)
        if source.standardizedFileURL.resolvingSymlinksInPath() == destination.standardizedFileURL.resolvingSymlinksInPath() {
            statusMessage = String(localized: "trim.save.overwriteSource")
            return false
        }
        let relative = TrimService.warehouseRelativePath(of: destination, warehouseRoot: root)
        isBusy = true
        trimExportFraction = 0
        defer {
            isBusy = false
            trimExportFraction = nil
        }
        do {
            let accessed = destination.startAccessingSecurityScopedResource()
            defer {
                if accessed { destination.stopAccessingSecurityScopedResource() }
            }
            try await TrimService.exportClip(source: source, destination: destination, start: start, end: end) { [weak self] fraction in
                Task { @MainActor in
                    self?.noteTrimExportFraction(fraction)
                }
            }
            if let relative {
                let created = try registerTrimmedClip(
                    footage: footage,
                    warehouse: warehouse,
                    relative: relative,
                    destination: destination,
                    start: start,
                    end: end
                )
                selectOnly(created.id)
                presentFocusedMedia()
                Task { await enrichRegisteredClip(created, warehouseRoot: root) }
            } else {
                selectOnly(footage.id)
                presentFocusedMedia()
            }
            trimSession = nil
            statusMessage = ""
            return true
        } catch {
            statusMessage = error.localizedDescription
            return false
        }
    }

    private func noteTrimExportFraction(_ fraction: Double) {
        guard trimExportFraction != nil else { return }
        let clamped = min(max(fraction, 0), 1)
        if let current = trimExportFraction, abs(current - clamped) < 0.01, clamped < 0.99 { return }
        trimExportFraction = clamped
    }

    private func registerTrimmedClip(
        footage: Footage,
        warehouse: WarehouseRuntime,
        relative: String,
        destination: URL,
        start: Double,
        end: Double
    ) throws -> Footage {
        let attrs = try FileManager.default.attributesOfItem(atPath: destination.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = Int64((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? Date().timeIntervalSince1970)
        let existing = warehouse.footage.first { $0.relativePath == relative }
        let createdID = existing?.id ?? UUID()
        let snap = FootageSnapshot(
            id: createdID,
            relativePath: relative,
            filename: destination.lastPathComponent,
            size: size,
            mtime: mtime,
            contentHash: nil,
            phash: nil,
            status: .available,
            tags: existing?.tags ?? [],
            userNotes: existing?.userNotes ?? "",
            parentID: footage.id,
            duration: max(end - start, TrimService.minimumDuration),
            width: footage.width,
            height: footage.height,
            capturedAt: footage.capturedAt,
            needsReanalysis: true,
            capturedAtLocal: footage.capturedAtLocal,
            capturedAtHasTimeZone: footage.capturedAtHasTimeZone,
            capturedAtSource: footage.capturedAtSource,
            latitude: footage.latitude,
            longitude: footage.longitude,
            altitude: footage.altitude,
            gpsSource: footage.gpsSource
        )
        let db = try openDatabase(for: warehouse.preference)
        if existing == nil {
            try db.insert(snap)
        } else {
            try db.update(snap)
        }
        let created = Footage(
            id: createdID,
            warehouseID: footage.warehouseID,
            relativePath: relative,
            filename: snap.filename,
            size: size,
            mtime: mtime,
            contentHash: nil,
            phash: nil,
            status: .available,
            duration: snap.duration,
            width: footage.width,
            height: footage.height,
            createdAt: existing?.createdAt ?? Date(),
            updatedAt: Date(),
            parentID: footage.id,
            userNotes: snap.userNotes,
            tags: snap.tags,
            capturedAt: footage.capturedAt,
            capturedAtLocal: footage.capturedAtLocal,
            capturedAtHasTimeZone: footage.capturedAtHasTimeZone,
            capturedAtSource: footage.capturedAtSource,
            latitude: footage.latitude,
            longitude: footage.longitude,
            altitude: footage.altitude,
            gpsSource: footage.gpsSource
        )
        upsertFootage(created)
        return created
    }

    private func selectOnly(_ id: UUID) {
        selectedIDs = [id]
        focusedFootageID = id
    }

    private func upsertFootage(_ footage: Footage) {
        guard let index = warehouses.firstIndex(where: { $0.id == footage.warehouseID }) else { return }
        let current = warehouses[index]
        var list = current.footage
        if let existing = list.firstIndex(where: { $0.id == footage.id }) {
            list[existing] = footage
        } else {
            list.append(footage)
        }
        warehouses[index] = current.updating(footage: list)
        rebuildVisibleResults()
    }

    private func enrichRegisteredClip(_ footage: Footage, warehouseRoot: URL) async {
        let source = footage.absoluteURL(warehouseRoot: warehouseRoot)
        let thumb = ThumbnailService.thumbnailFileURL(warehouseRoot: warehouseRoot, footageID: footage.id)
        let hash = await Task.detached(priority: .utility) {
            try? FileHasher().hashFile(at: source)
        }.value
        let analysis = await ThumbnailService.analyze(url: source, thumbnailURL: thumb)
        guard let db = databases[footage.warehouseID] else { return }
        if let hash {
            var snap = footage.snapshot()
            snap.contentHash = hash
            // Not the tags and notes: they may have been edited while this was reading the file.
            try? db.updateFile(snap)
        }
        try? db.updateAnalysis(
            id: footage.id,
            phash: analysis.phash,
            duration: analysis.duration ?? footage.duration,
            width: analysis.width ?? footage.width,
            height: analysis.height ?? footage.height
        )
        if var latest = self.footage(id: footage.id) {
            latest.contentHash = hash ?? latest.contentHash
            latest.phash = analysis.phash ?? latest.phash
            latest.duration = analysis.duration ?? latest.duration
            latest.width = analysis.width ?? latest.width
            latest.height = analysis.height ?? latest.height
            upsertFootage(latest)
        }
        thumbRefreshToken += 1
    }

    func selectSingle(_ id: UUID, modifiers: NSEvent.ModifierFlags) {
        activateMediaListKeys()
        if modifiers.contains(.command) {
            if selectedIDs.contains(id) {
                selectedIDs.remove(id)
                if focusedFootageID == id {
                    focusedFootageID = selectedIDs.first
                }
            } else {
                selectedIDs.insert(id)
                focusedFootageID = id
            }
            selectionAnchorID = focusedFootageID
        } else if modifiers.contains(.shift) {
            let ids = visibleResults.map(\.id)
            let last = selectionAnchorID ?? focusedFootageID ?? selectedIDs.first
            guard let last, let from = ids.firstIndex(of: last), let to = ids.firstIndex(of: id) else {
                selectedIDs = [id]
                focusedFootageID = id
                selectionAnchorID = id
                presentFocusedMedia()
                return
            }
            let range = from <= to ? ids[from...to] : ids[to...from]
            selectedIDs = Set(range)
            focusedFootageID = id
        } else {
            selectedIDs = [id]
            focusedFootageID = id
            selectionAnchorID = id
        }
        presentFocusedMedia()
    }

    func updateGridColumnCount(width: CGFloat) {
        lastGridWidth = width
        applyGridColumnCount(GridNavigation.columnCount(width: width))
    }

    func updateGridColumnCount(fromCellOrigins origins: [CGPoint]) {
        guard !origins.isEmpty else { return }
        applyGridColumnCount(GridNavigation.columnCount(fromCellOrigins: origins))
    }

    private func applyGridColumnCount(_ columns: Int) {
        let columns = max(1, columns)
        if gridColumnCount != columns {
            gridColumnCount = columns
        }
    }

    func moveLibrarySelection(_ direction: GridNavigation.Direction, extend: Bool) {
        let ids = visibleResults.map(\.id)
        guard !ids.isEmpty else { return }
        let current = focusedFootageID.flatMap { ids.firstIndex(of: $0) }
            ?? ids.firstIndex(where: { selectedIDs.contains($0) })
        let nextIndex: Int
        if let current {
            guard let moved = GridNavigation.index(
                moving: direction,
                from: current,
                count: ids.count,
                columns: gridColumnCount
            ) else { return }
            nextIndex = moved
        } else {
            nextIndex = (direction == .left || direction == .up) ? ids.count - 1 : 0
        }
        selectSingle(ids[nextIndex], modifiers: extend ? .shift : [])
    }

    func stepLibraryMedia(_ delta: Int) {
        let ids = visibleResults.map(\.id)
        guard !ids.isEmpty else { return }
        let current = focusedFootageID.flatMap { ids.firstIndex(of: $0) }
            ?? ids.firstIndex(where: { selectedIDs.contains($0) })
        let start = current ?? (delta > 0 ? -1 : ids.count)
        guard let nextIndex = GridNavigation.linearIndex(moving: delta, from: start, count: ids.count) else { return }
        selectSingle(ids[nextIndex], modifiers: [])
    }

    func stepFullscreenMedia(_ delta: Int) {
        guard playback.isFullscreen else { return }
        let ids = fullscreenPlaylistIDs()
        guard !ids.isEmpty else { return }
        let current = focusedFootageID.flatMap { ids.firstIndex(of: $0) }
            ?? ids.firstIndex(where: { selectedIDs.contains($0) })
        let start = current ?? (delta > 0 ? -1 : ids.count)
        guard let nextIndex = GridNavigation.firstPresentableIndex(
            moving: delta,
            from: start,
            count: ids.count,
            isPresentable: { canPresentInPlayer(ids[$0]) }
        ) else { return }
        selectSingle(ids[nextIndex], modifiers: [])
        playback.play()
    }

    private func fullscreenPlaylistIDs() -> [UUID] {
        if duplicatesKeyboardActive > 0, let pair = currentDuplicatePair() {
            return duplicateMembers(pair).map(\.id)
        }
        return visibleResults.map(\.id)
    }

    private func canPresentInPlayer(_ id: UUID) -> Bool {
        guard let footage = warehouses.flatMap(\.footage).first(where: { $0.id == id }) else { return false }
        guard footage.status == .available else { return false }
        guard let warehouse = warehouses.first(where: { $0.id == footage.warehouseID }), warehouse.isOnline else {
            return false
        }
        return true
    }

    func selectAllVisible() {
        let ids = visibleResults.map(\.id)
        guard !ids.isEmpty else { return }
        selectedIDs = Set(ids)
        if let focusedFootageID, selectedIDs.contains(focusedFootageID) {
            presentFocusedMedia()
            return
        }
        focusedFootageID = ids.first
        selectionAnchorID = focusedFootageID
        presentFocusedMedia()
    }

    func clearSelection() {
        selectedIDs = []
        focusedFootageID = nil
        selectionAnchorID = nil
        playback.present(nil)
    }

    func exitFullscreenOrClearSelection() {
        if playback.isFullscreen {
            playback.exitFullscreen()
        } else {
            clearSelection()
        }
    }

    var canUseDualScreen: Bool { attachedDisplays.count > 1 }

    var resolvedPrimaryDisplayID: UInt32? {
        if let stored = preference.primaryDisplayID, DisplayLayout.screen(id: stored, in: attachedDisplays) != nil {
            return stored
        }
        let libraryID = libraryNSScreen().map { DisplayLayout.displayID(of: $0) }
        return DisplayLayout.defaultPrimaryID(libraryScreenID: libraryID, screens: attachedDisplays)
    }

    func toggleDualScreen() {
        if isDualScreen {
            exitDualScreen()
        } else {
            enterDualScreen()
        }
    }

    func enterDualScreen() {
        refreshAttachedDisplays()
        guard canUseDualScreen else { return }
        if savedLibraryFrame == nil {
            savedLibraryFrame = DisplayLayout.taggedWindow(Self.libraryWindowID)?.frame
        }
        if preference.primaryDisplayID == nil || DisplayLayout.screen(id: preference.primaryDisplayID, in: attachedDisplays) == nil {
            preference.primaryDisplayID = resolvedPrimaryDisplayID
            persistPreference()
        }
        isDualScreen = true
        if playback.isFullscreen {
            playback.exitFullscreen()
        }
        openPlayerStage = true
        presentFocusedMedia()
        DispatchQueue.main.async { [weak self] in
            self?.layoutDualScreenWindows()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.layoutDualScreenWindows()
        }
    }

    var canSwapItineraryPanes: Bool {
        ItineraryPlayerPlacement.canSwapPanes(
            isItinerary: isShowingItineraryMap,
            isDualScreen: isDualScreen,
            isFullscreen: playback.isFullscreen
        )
    }

    func toggleItineraryPanes() {
        guard canSwapItineraryPanes else { return }
        dualScreenItineraryMapOnPrimary.toggle()
    }

    func exitDualScreen() {
        guard isDualScreen else { return }
        exitingDualScreen = true
        dualScreenItineraryMapOnPrimary = false
        isDualScreen = false
        openPlayerStage = false
        if playback.isFullscreen {
            playback.exitFullscreen()
        }
        restoreLibraryFrame()
        // 單螢幕看行程時地圖佔掉播放區，另一台還在播的影片要卸掉，不然聲音留在背景。
        presentFocusedMedia()
        exitingDualScreen = false
    }

    func choosePrimaryDisplay(id: UInt32) {
        guard DisplayLayout.screen(id: id, in: attachedDisplays) != nil else { return }
        preference.primaryDisplayID = id
        persistPreference()
        if isDualScreen {
            layoutDualScreenWindows()
        }
    }

    func notePlayerStageAppeared() {
        refreshAttachedDisplays()
        if !isDualScreen {
            guard canUseDualScreen else {
                openPlayerStage = false
                return
            }
            enterDualScreen()
            return
        }
        layoutDualScreenWindows()
    }

    func notePlayerStageClosed() {
        guard isDualScreen, !exitingDualScreen else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isDualScreen, !self.exitingDualScreen else { return }
            if DisplayLayout.taggedWindow(Self.playerStageWindowID) == nil {
                self.exitDualScreen()
            }
        }
    }

    func refreshAttachedDisplays() {
        attachedDisplays = DisplayLayout.screens()
        if isDualScreen, attachedDisplays.count < 2 {
            exitDualScreen()
        }
    }

    func layoutDualScreenWindows() {
        guard isDualScreen else { return }
        refreshAttachedDisplays()
        guard canUseDualScreen, let primaryID = resolvedPrimaryDisplayID else {
            exitDualScreen()
            return
        }
        let libraryID = DisplayLayout.counterpart(to: primaryID, in: attachedDisplays)?.id
        if let player = DisplayLayout.taggedWindow(Self.playerStageWindowID),
           let screen = DisplayLayout.nsScreen(id: primaryID) {
            place(player, on: screen)
        }
        if let libraryID, let library = DisplayLayout.taggedWindow(Self.libraryWindowID),
           let screen = DisplayLayout.nsScreen(id: libraryID) {
            place(library, on: screen)
            library.makeKeyAndOrderFront(nil)
            DispatchQueue.main.async { [weak self] in
                self?.activateMediaListKeys()
            }
        }
    }

    func activateMediaListKeys() {
        libraryGridFocused = true
        libraryGridClickedLast = true
        if Self.isLibraryKeyWindow {
            GridFocusCatcher.claimFirstResponder()
        }
    }

    private func place(_ window: NSWindow, on screen: NSScreen) {
        window.setFrame(screen.visibleFrame, display: true)
        window.orderFront(nil)
    }

    private func libraryNSScreen() -> NSScreen? {
        DisplayLayout.taggedWindow(Self.libraryWindowID)?.screen ?? NSScreen.main
    }

    private func restoreLibraryFrame() {
        guard let library = DisplayLayout.taggedWindow(Self.libraryWindowID) else {
            savedLibraryFrame = nil
            return
        }
        if let savedLibraryFrame {
            library.setFrame(savedLibraryFrame, display: true)
        }
        self.savedLibraryFrame = nil
    }

    private func installScreenObserver() {
        removeScreenObserver()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshAttachedDisplays()
                if self?.isDualScreen == true {
                    self?.layoutDualScreenWindows()
                }
            }
        }
    }

    private func removeScreenObserver() {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
    }

    func toggleSelectedFullscreen() {
        switch ItineraryPlayerPlacement.fullscreenWindow(
            isItinerary: isShowingItineraryMap,
            isDualScreen: isDualScreen,
            mapOnPrimary: dualScreenItineraryMapOnPrimary
        ) {
        case .playerStage:
            DisplayLayout.taggedWindow(Self.playerStageWindowID)?.makeKeyAndOrderFront(nil)
        case .library:
            DisplayLayout.taggedWindow(Self.libraryWindowID)?.makeKeyAndOrderFront(nil)
        default:
            break
        }
        if playback.isFullscreen {
            playback.toggleFullscreen()
            return
        }
        if focusedFootageID == nil, duplicatesKeyboardActive > 0,
           let pair = currentDuplicatePair() {
            let keeper = duplicateMembers(pair).first
            focusedFootageID = keeper?.id
            if let id = keeper?.id {
                selectedIDs = [id]
            }
        }
        presentFocusedMedia()
        guard playback.media != nil else { return }
        playback.toggleFullscreen()
    }

    private func handleFontSizeKey(_ event: NSEvent) -> Bool {
        guard isCommandPlusMinus(event) else { return false }
        let chars = event.charactersIgnoringModifiers ?? ""
        if chars == "=" || chars == "+" {
            enlargeFont()
            return true
        }
        if chars == "-" || chars == "_" {
            shrinkFont()
            return true
        }
        return false
    }

    private func handleLibrarySelectAllKey(_ event: NSEvent) -> Bool {
        guard commandModifiers(event) == .command else { return false }
        let chars = (event.charactersIgnoringModifiers ?? "").lowercased()
        guard chars == "a" else { return false }
        guard ShortcutKeyPolicy.allowsSelectAll(window: Self.currentShortcutWindow, isDualScreen: isDualScreen) else {
            return false
        }
        selectAllVisible()
        return true
    }

    private func isCommandPlusMinus(_ event: NSEvent) -> Bool {
        let mods = commandModifiers(event)
        return mods == .command || mods == [.command, .shift]
    }

    private func commandModifiers(_ event: NSEvent) -> NSEvent.ModifierFlags {
        event.modifierFlags.intersection([.command, .shift, .option, .control])
    }

    private func hintSwitchInputSourceIfNeeded(_ event: NSEvent) {
        guard ShortcutKeys.shouldHintSwitchInputSource(
            characters: event.characters,
            keyCode: event.keyCode,
            boundLetterKeyCodes: preference.shortcuts.letterKeyCodes
        ) else { return }
        let now = Date()
        guard now.timeIntervalSince(lastInputSourceHintAt) > 8 else { return }
        lastInputSourceHintAt = now
        showTemporaryStatus(String(localized: "status.switchInputSource"))
    }

    func showTemporaryStatus(_ message: String, seconds: Double = 10) {
        statusMessage = message
        let token = UUID()
        statusHintToken = token
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            if statusHintToken == token, statusMessage == message {
                statusMessage = ""
            }
        }
    }

    func revealInFinder(_ footage: Footage) {
        guard footage.status == .available else {
            openContainingFolder(footage)
            return
        }
        guard let warehouse = warehouses.first(where: { $0.id == footage.warehouseID }), warehouse.isOnline else { return }
        NSWorkspace.shared.activateFileViewerSelecting([footage.absoluteURL(warehouseRoot: warehouse.preference.url)])
    }

    func openContainingFolder(_ footage: Footage) {
        guard let warehouse = warehouses.first(where: { $0.id == footage.warehouseID }) else { return }
        let fileURL = footage.absoluteURL(warehouseRoot: warehouse.preference.url)
        let folder = fileURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: folder.path) {
            NSWorkspace.shared.open(folder)
            return
        }
        if warehouse.isOnline, FileManager.default.fileExists(atPath: warehouse.preference.url.path) {
            NSWorkspace.shared.open(warehouse.preference.url)
            return
        }
        statusMessage = String(localized: "finder.folderMissing")
    }

    func shouldOfferOpenWith(for footage: Footage) -> Bool {
        guard footage.status == .available, existingFileURL(for: footage.id) != nil else { return false }
        if footage.isTooSmallToPreview { return true }
        guard focusedFootage?.id == footage.id else { return false }
        return playback.didFailToLoad || playback.isIncompleteFile
    }

    func otherAppChoices(for footage: Footage) -> [ExternalMediaOpen.AppChoice] {
        guard let url = existingFileURL(for: footage.id) else { return [] }
        return ExternalMediaOpen.menuApps(for: url, kind: footage.mediaKind)
    }

    func openInOtherApp(_ footage: Footage, appURL: URL?) {
        guard let url = existingFileURL(for: footage.id) else {
            statusMessage = String(localized: "openWith.missing")
            return
        }
        ExternalMediaOpen.open(url, with: appURL) { [weak self] in
            self?.statusMessage = String(localized: "openWith.failed")
        }
    }

    func chooseAppToOpen(_ footage: Footage) {
        guard let url = existingFileURL(for: footage.id) else {
            statusMessage = String(localized: "openWith.missing")
            return
        }
        ExternalMediaOpen.chooseApp(for: url, from: NSApp.keyWindow) { [weak self] in
            self?.statusMessage = String(localized: "openWith.failed")
        }
    }

    // MARK: - 刪除找不到的紀錄（只刪資料，永遠不碰檔案）

    /// 右鍵選單：點的那支在選取裡就看整個選取，否則只看那一支；只刪其中「找不到」的紀錄。
    func requestDeleteMissing(clicked id: UUID) {
        requestDeleteMissing(MissingDeletePolicy.candidateIDs(clicked: id, selectedIDs: selectedIDs))
    }

    /// 右鍵選單上要刪的筆數（只算找不到的）。
    func missingDeleteCount(clicked id: UUID) -> Int {
        MissingDeletePolicy.targetIDs(clicked: id, selectedIDs: selectedIDs) { self.footage(id: $0)?.status }.count
    }

    /// ⌘⌫ 與檢視器：刪選取裡找不到的紀錄。
    func requestDeleteMissingInSelection() {
        requestDeleteMissing(selectedIDs)
    }

    /// 一筆直接刪；兩筆以上先問。檔案還在的直接略過，不報錯；倉庫沒接上的也略過，狀態列說幾筆。
    func requestDeleteMissing(_ ids: Set<UUID>) {
        guard pendingMissingDeleteIDs == nil else { return }
        let missing = MissingDeletePolicy.missingIDs(in: ids) { self.footage(id: $0)?.status }
        guard !missing.isEmpty else { return }
        let split = MissingDeletePolicy.split(missing, isOnline: isMissingRecordWritable)
        guard !split.deletable.isEmpty else {
            reportMissingDelete(failed: 0, skippedOffline: split.offline.count)
            return
        }
        if MissingDeletePolicy.needsConfirmation(count: split.deletable.count) {
            pendingMissingDeleteIDs = split.deletable
            reportMissingDelete(failed: 0, skippedOffline: split.offline.count)
        } else {
            removeMissingRecords(split.deletable, skippedOffline: split.offline.count)
        }
    }

    /// 「找不到的」清單上方的「全部刪掉」：兩筆以上會先問。
    func proposeDeleteAllVisibleMissing() {
        requestDeleteMissing(visibleMissingIDs)
    }

    func cancelMissingDelete() {
        pendingMissingDeleteIDs = nil
    }

    func confirmDeleteMissing() {
        guard let ids = pendingMissingDeleteIDs else { return }
        pendingMissingDeleteIDs = nil
        // 確認框開著時倉庫可能被拔掉，再分一次。
        let split = MissingDeletePolicy.split(ids, isOnline: isMissingRecordWritable)
        guard !split.deletable.isEmpty else {
            reportMissingDelete(failed: 0, skippedOffline: split.offline.count)
            return
        }
        removeMissingRecords(split.deletable, skippedOffline: split.offline.count)
    }

    /// 紀錄寫在倉庫裡的資料庫，倉庫沒接上（或正在退出）就刪不到。
    private func isMissingRecordWritable(_ footageID: UUID) -> Bool {
        guard let warehouseID = footage(id: footageID)?.warehouseID else { return false }
        return databases[warehouseID] != nil
            && !ejectingWarehouseIDs.contains(warehouseID)
            && warehouses.first(where: { $0.id == warehouseID })?.isOnline == true
    }

    private func reportMissingDelete(failed: Int, skippedOffline: Int) {
        var parts: [String] = []
        if skippedOffline > 0 {
            parts.append(String(format: String(localized: "missing.deleteSkippedOffline"), locale: .current, skippedOffline))
        }
        if failed > 0 {
            parts.append(String(format: String(localized: "missing.deleteFailed"), locale: .current, failed))
            statusMessage = parts.joined(separator: " ")
        } else if !parts.isEmpty {
            showTemporaryStatus(parts.joined(separator: " "))
        }
    }

    /// 只刪資料庫紀錄，而且只刪狀態仍是「找不到」的；磁碟上的檔案一律不動。
    private func removeMissingRecords(_ ids: Set<UUID>, skippedOffline: Int = 0) {
        let items = ids.compactMap { footage(id: $0) }.filter { $0.status == .missing }
        guard !items.isEmpty else {
            reportMissingDelete(failed: 0, skippedOffline: skippedOffline)
            return
        }
        // 刪之前的畫面順序，刪完拿來找下一支。
        let order = visibleResults.map(\.id)
        let previousSelection = selectedIDs
        discardedFootageIDs.formUnion(items.map(\.id))
        let grouped = Dictionary(grouping: items, by: \.warehouseID)
        var removed = Set<UUID>()
        var failed = 0
        for (warehouseID, list) in grouped {
            guard let db = databases[warehouseID] else {
                failed += list.count
                discardedFootageIDs.subtract(list.map(\.id))
                continue
            }
            var gone = Set<UUID>()
            for item in list {
                do {
                    try db.removeFootage(id: item.id)
                    gone.insert(item.id)
                } catch {
                    discardedFootageIDs.remove(item.id)
                    failed += 1
                }
            }
            if !gone.isEmpty {
                patchWarehouse(warehouseID, removing: gone)
                removed.formUnion(gone)
            }
        }
        selectedIDs.subtract(removed)
        let focusRemoved = focusedFootageID.map { removed.contains($0) } ?? false
        let selectionEmptied = selectedIDs.isEmpty && !removed.isDisjoint(with: previousSelection)
        if focusRemoved || selectionEmptied {
            // 焦點移到畫面上的下一支（最後一支就往前）。選取裡還有別的，就只在選取裡找。
            let remaining = selectedIDs
            let next = MissingDeletePolicy.nextFocus(
                order: order,
                removed: removed,
                anchor: focusedFootageID
            ) { remaining.isEmpty || remaining.contains($0) }
            if remaining.isEmpty, let next {
                selectOnly(next)
                selectionAnchorID = next
            } else {
                focusedFootageID = next ?? selectedIDs.first
            }
            presentFocusedMedia()
        }
        reportMissingDelete(failed: failed, skippedOffline: skippedOffline)
    }

    private func rememberRecentCustomTags(_ values: [String]) {
        let next = TagAssignment.rememberRecent(preference.recentCustomTags, used: values)
        guard next != preference.recentCustomTags else { return }
        preference.recentCustomTags = next
        persistPreference()
    }

    func persistPreference() {
        do {
            try store.save(preference)
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func reconcileOnlineWarehouses() async {
        if reconcileRunning { return }
        reconcileRunning = true
        defer { reconcileRunning = false }
        for warehouse in preference.warehouses where isAvailable(warehouse) {
            await reconcile(warehouseID: warehouse.id)
        }
        refreshOnlineState()
        reloadFootage()
    }

    private func reconcile(warehouseID: UUID) async {
        guard let item = preference.warehouses.first(where: { $0.id == warehouseID }) else { return }
        guard WarehouseEject.shouldStartReconcile(
            warehouseID,
            isAvailable: isAvailable(item),
            aborted: ejectAbortFlags.contains(warehouseID),
            running: activeReconcileIDs
        ) else { return }
        activeReconcileIDs.insert(warehouseID)
        defer { activeReconcileIDs.remove(warehouseID) }
        var ownStatus: String?
        setReconciling(warehouseID, true)
        reloadFootage()
        do {
            let db = try openDatabase(for: item)
            let existing = try await loadSnapshotsOffMain(db)
            let root = item.url
            let warehouseName = item.name
            publishProgress(
                ScanProgress(
                    warehouseName: warehouseName,
                    warehouseID: item.id,
                    phase: .scanning,
                    currentFile: "",
                    completed: 0,
                    total: existing.count
                ),
                force: true
            )

            let scan = await scanDiskOffMain(
                root: root,
                warehouseID: warehouseID,
                warehouseName: warehouseName,
                estimatedTotal: existing.count
            )
            // An eject cut the scan short: the file list is partial, so never plan or apply it,
            // even if the eject has been called off since.
            if scan.stoppedEarly { throw CancellationError() }
            try throwIfEjecting(warehouseID)

            guard let outcome = await planOffMain(
                existing: existing,
                disk: scan.entries,
                root: root,
                warehouseID: warehouseID,
                warehouseName: warehouseName
            ) else { throw CancellationError() }

            publishProgress(
                ScanProgress(
                    warehouseName: warehouseName,
                    warehouseID: warehouseID,
                    phase: .finishing,
                    currentFile: "",
                    completed: 1,
                    total: 1
                ),
                force: true
            )
            try throwIfEjecting(warehouseID)
            let applied = outcome.omitting(ids: discardedFootageIDs)
            try await applyOutcomeOffMain(db, applied)
            reloadFootage()
            try await analyzeIfNeeded(db: db, outcome: applied, root: root, warehouseName: warehouseName, warehouseID: warehouseID)
        } catch {
            let closed = (error as? WarehouseDBError).map { if case .closed = $0 { return true } else { return false } } ?? false
            if !(error is CancellationError), !closed, !ejectAbortFlags.contains(warehouseID) {
                statusMessage = error.localizedDescription
                ownStatus = statusMessage
            }
        }
        setReconciling(warehouseID, false)
        thumbRefreshToken += 1
        await Task.yield()
        reloadFootage()
        scanProgress = nil
        // Only clear what this reconcile put there; an eject on another disk may have said "可以拔掉 X 了".
        if let ownStatus, statusMessage == ownStatus {
            statusMessage = ""
        }
    }

    private func throwIfEjecting(_ warehouseID: UUID) throws {
        if ejectAbortFlags.contains(warehouseID) { throw CancellationError() }
    }

    private func scanDiskOffMain(
        root: URL,
        warehouseID: UUID,
        warehouseName: String,
        estimatedTotal: Int
    ) async -> DiskScanResult {
        await withCheckedContinuation { continuation in
            let abort = ejectAbortFlags
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let entries = ReconcileService.scanDiskResult(
                    root: root,
                    shouldStop: { abort.contains(warehouseID) }
                ) { path, found in
                    let total = max(estimatedTotal, found)
                    DispatchQueue.main.async {
                        self?.publishProgress(
                            ScanProgress(
                                warehouseName: warehouseName,
                                warehouseID: warehouseID,
                                phase: .scanning,
                                currentFile: path,
                                completed: found,
                                total: total
                            )
                        )
                    }
                }
                continuation.resume(returning: entries)
            }
        }
    }

    private func loadSnapshotsOffMain(_ db: WarehouseDatabase) async throws -> [FootageSnapshot] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try db.allFootage().map { $0.snapshot() })
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func applyOutcomeOffMain(_ db: WarehouseDatabase, _ outcome: ReconcileOutcome) async throws {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try db.apply(outcome: outcome)
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func planOffMain(
        existing: [FootageSnapshot],
        disk: [DiskEntry],
        root: URL,
        warehouseID: UUID,
        warehouseName: String
    ) async -> ReconcileOutcome? {
        let needHash = ReconcileService.pathsNeedingHash(existing: existing, disk: disk)
        var cache: [String: String] = [:]
        if !needHash.isEmpty {
            publishProgress(
                ScanProgress(
                    warehouseName: warehouseName,
                    warehouseID: warehouseID,
                    phase: .identifying,
                    currentFile: needHash[0],
                    completed: 0,
                    total: needHash.count
                ),
                force: true
            )
            cache = await hashDiskPaths(
                needHash,
                root: root,
                warehouseID: warehouseID,
                warehouseName: warehouseName
            )
        }
        let abort = ejectAbortFlags
        let skippedHash = WarehouseAbortFlags()
        let outcome = await Task.detached(priority: .userInitiated) {
            let hasher = FileHasher()
            return ReconcileService.plan(existing: existing, disk: disk, hashOf: { relative in
                if let cached = cache[relative] { return cached }
                if abort.contains(warehouseID) {
                    skippedHash.insert([warehouseID])
                    return ""
                }
                let url = root.appendingPathComponent(relative)
                return (try? hasher.hashFile(at: url)) ?? ""
            })
        }.value
        // Hashes skipped for an eject make the plan wrong: drop it instead of applying it.
        return skippedHash.isEmpty ? outcome : nil
    }

    private func hashDiskPaths(
        _ paths: [String],
        root: URL,
        warehouseID: UUID,
        warehouseName: String
    ) async -> [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(paths.count)
        await withTaskGroup(of: (String, String).self) { group in
            var submitted = 0
            var finished = 0
            func submitMore() {
                while submitted < paths.count, submitted - finished < ReconcileService.hashConcurrency,
                      !ejectAbortFlags.contains(warehouseID) {
                    let path = paths[submitted]
                    submitted += 1
                    let url = root.appendingPathComponent(path)
                    group.addTask {
                        let hash = (try? FileHasher().hashFile(at: url)) ?? ""
                        return (path, hash)
                    }
                }
            }
            submitMore()
            for await (path, hash) in group {
                finished += 1
                result[path] = hash
                publishProgress(
                    ScanProgress(
                        warehouseName: warehouseName,
                        warehouseID: warehouseID,
                        phase: .identifying,
                        currentFile: path,
                        completed: finished,
                        total: paths.count
                    )
                )
                submitMore()
            }
        }
        return result
    }

    private func analyzeIfNeeded(
        db: WarehouseDatabase,
        outcome: ReconcileOutcome,
        root: URL,
        warehouseName: String,
        warehouseID: UUID
    ) async throws {
        let thumbs = db.thumbsURL
        let pending = outcome.records.filter { record in
            let thumbExists = FileManager.default.fileExists(
                atPath: thumbs.appendingPathComponent("\(record.id.uuidString).jpg").path
            )
            return ThumbnailService.shouldAnalyze(record, thumbExists: thumbExists)
        }
        for record in pending where record.needsReanalysis {
            try? FileManager.default.removeItem(at: thumbs.appendingPathComponent("\(record.id.uuidString).jpg"))
        }
        try await refreshCaptureMetadata(db: db, outcome: outcome, root: root, warehouseName: warehouseName, warehouseID: warehouseID)
        guard !pending.isEmpty else { return }
        var submitted = 0
        var completed = 0
        try await withThrowingTaskGroup(of: (Int, UUID, String, MediaAnalysis).self) { group in
            func submitMore() {
                while submitted < pending.count, submitted - completed < ThumbnailService.analyzeConcurrency,
                      !ejectAbortFlags.contains(warehouseID) {
                    let index = submitted
                    let record = pending[index]
                    submitted += 1
                    let source = root.appendingPathComponent(record.relativePath)
                    let thumb = thumbs.appendingPathComponent("\(record.id.uuidString).jpg")
                    group.addTask {
                        let analysis = await ThumbnailService.analyze(url: source, thumbnailURL: thumb)
                        return (index, record.id, record.relativePath, analysis)
                    }
                }
            }

            submitMore()
            for try await (index, id, path, analysis) in group {
                try throwIfEjecting(warehouseID)
                try db.updateAnalysis(
                    id: id,
                    phash: analysis.phash,
                    duration: analysis.duration,
                    width: analysis.width,
                    height: analysis.height
                )
                completed += 1
                publishProgress(
                    ScanProgress(
                        warehouseName: warehouseName,
                        warehouseID: warehouseID,
                        phase: .analyzing,
                        currentFile: path,
                        completed: completed,
                        total: pending.count
                    ),
                    force: index == 0 || completed == pending.count
                )
                submitMore()
            }
        }
        publishProgress(
            ScanProgress(
                warehouseName: warehouseName,
                warehouseID: warehouseID,
                phase: .analyzing,
                currentFile: pending.last?.relativePath ?? "",
                completed: pending.count,
                total: pending.count
            ),
            force: true
        )
    }

    private func refreshCaptureMetadata(
        db: WarehouseDatabase,
        outcome: ReconcileOutcome,
        root: URL,
        warehouseName: String,
        warehouseID: UUID
    ) async throws {
        let pending = outcome.records.filter { record in
            guard record.status == .available else { return false }
            let missingTime = record.capturedAt == nil && (record.capturedAtLocal == nil || record.capturedAtLocal?.isEmpty == true)
            return record.needsReanalysis || missingTime
        }
        guard !pending.isEmpty else { return }
        let skipImplausible = preference.ai.skipImplausibleCaptureDates
        var submitted = 0
        var completed = 0
        try await withThrowingTaskGroup(of: (Int, MediaMetadataSnapshot).self) { group in
            func submitMore() {
                while submitted < pending.count, submitted - completed < ThumbnailService.analyzeConcurrency,
                      !ejectAbortFlags.contains(warehouseID) {
                    let index = submitted
                    let record = pending[index]
                    submitted += 1
                    let source = root.appendingPathComponent(record.relativePath)
                    group.addTask {
                        let live = await MediaMetadata.read(url: source, skipImplausibleHeader: skipImplausible)
                        return (index, live)
                    }
                }
            }

            submitMore()
            for try await (index, live) in group {
                try throwIfEjecting(warehouseID)
                let record = pending[index]
                // The scan's copy is old by now; a place the user gave meanwhile has to stay.
                let stored = footage(id: record.id)?.captureMetadata ?? record.captureMetadata
                let replaceTime = record.needsReanalysis || (
                    stored.capturedAt == nil && (stored.capturedAtLocal == nil || stored.capturedAtLocal?.isEmpty == true)
                )
                try db.updateCaptureMetadata(id: record.id, capture: stored.merging(live: live, replaceTime: replaceTime))
                completed += 1
                publishProgress(
                    ScanProgress(
                        warehouseName: warehouseName,
                        warehouseID: warehouseID,
                        phase: .analyzing,
                        currentFile: record.relativePath,
                        completed: completed,
                        total: pending.count
                    ),
                    force: index == 0 || completed == pending.count
                )
                submitMore()
            }
        }
    }

    private func publishProgress(_ progress: ScanProgress, force: Bool = false) {
        let now = Date().timeIntervalSince1970
        if !force, now - lastProgressPublish < 0.08 { return }
        lastProgressPublish = now
        scanProgress = progress
        if statusMessage != stickyStatusMessage {
            statusMessage = ""
        }
    }

    func reloadFootage() {
        warehouses = preference.warehouses.map { item in
            let online = isAvailable(item)
            let existing = warehouses.first(where: { $0.id == item.id })
            if online, let db = try? openDatabase(for: item) {
                let cleared = (try? db.clearMisplacedGPS()) ?? []
                var itineraries = ItineraryStore.load(root: item.url)
                if !cleared.isEmpty {
                    itineraries = ItineraryBuilder.restoringPending(itineraries, clearedIDs: Set(cleared))
                    try? ItineraryStore.save(itineraries, root: item.url)
                }
                return WarehouseRuntime(
                    preference: item,
                    isOnline: true,
                    isReconciling: existing?.isReconciling ?? false,
                    footage: (try? db.allFootage()) ?? [],
                    groups: (try? db.duplicateGroups()) ?? [],
                    gpx: GPXLibrary.load(root: item.url),
                    itineraries: itineraries,
                    declinedRetouchIDs: RetouchStore.load(root: item.url)
                )
            }
            return WarehouseRuntime(
                preference: item,
                isOnline: false,
                isReconciling: false,
                footage: existing?.footage ?? [],
                groups: existing?.groups ?? [],
                gpx: existing?.gpx ?? .empty,
                itineraries: existing?.itineraries ?? ItineraryStore.load(root: item.url),
                declinedRetouchIDs: existing?.declinedRetouchIDs ?? RetouchStore.load(root: item.url)
            )
        }
        refreshLatestAIBatch()
        rebuildVisibleResults()
        // 重掃讀回新的拍攝時間／GPS 後，看著行程的話地標要跟著更新。
        refreshItineraryMapSnapshot()
    }

    private func refreshLatestAIBatch() {
        let online = Set(warehouses.filter(\.isOnline).map(\.id))
        let batches = databases.filter { online.contains($0.key) }.values.compactMap { try? $0.latestAIBatch() }
        guard var latest = batches.max(by: { $0.createdAt < $1.createdAt }) else {
            latestAIBatch = nil
            return
        }
        // One run can span warehouses.
        latest.itemCount = batches.filter { $0.id == latest.id }.reduce(0) { $0 + $1.itemCount }
        latestAIBatch = latest
    }

    /// Shows one item's new tags and description without reading every warehouse again.
    func showAIResult(for id: UUID) {
        guard let index = warehouses.firstIndex(where: { $0.footageByID[id] != nil }),
              let position = warehouses[index].footage.firstIndex(where: { $0.id == id }),
              let stored = try? databases[warehouses[index].id]?.aiState(of: id)
        else { return }
        warehouses[index].footage[position].tags = stored.tags
        warehouses[index].footage[position].aiDescription = stored.description
        warehouses[index].footageByID[id] = warehouses[index].footage[position]
    }

    private func rebuildVisibleResults() {
        let scopes = FootageFilter.resolvedScopes(selection: sidebarSelection, folderScopes: workFolders)
        scopedDuplicateGroups = DuplicateIndex.resolve(warehouses: warehouses, scopes: scopes)
        scopedRetouchPairs = RetouchIndex.resolve(warehouses: warehouses, scopes: scopes)
        sidebarCounts = FootageFilter.collectionCounts(
            warehouses: warehouses,
            scopes: scopes,
            duplicateGroups: scopedDuplicateGroups.count,
            retouchPairs: scopedRetouchPairs.count
        )
        // A group that left the list (its warehouse went offline or was ejected, or it was regrouped) takes its
        // pending delete and the duplicates selection with it. The view picks the first group still listed.
        if let pending = duplicatePendingDelete {
            duplicatePendingDelete = DuplicateIndex.refreshed(pending, in: scopedDuplicateGroups)
        }
        if duplicateSelectedGroupID != nil, DuplicateIndex.listed(duplicateSelectedGroupID, in: scopedDuplicateGroups) == nil {
            duplicateSelectedGroupID = nil
        }
        if case .collection(.duplicates) = sidebarSelection {
            visibleResults = []
            libraryEpoch += 1
            return
        }
        if case .collection(.retouch) = sidebarSelection {
            visibleResults = []
            libraryEpoch += 1
            return
        }
        let duplicateIDs = Set(scopedDuplicateGroups.flatMap { $0.members.map(\.id) })
        let items: [(Footage, SearchService.Context)] = warehouses.flatMap { warehouse in
            warehouse.footage.compactMap { footage in
                let context = SearchService.Context(
                    warehouseName: warehouse.preference.name,
                    warehousePath: warehouse.preference.path,
                    isOnline: warehouse.isOnline
                )
                guard FootageFilter.include(
                    footage: footage,
                    isOnline: context.isOnline,
                    selection: sidebarSelection,
                    isDuplicate: duplicateIDs.contains(footage.id),
                    folderScopes: workFolders,
                    gpx: warehouse.gpx,
                    itineraries: warehouse.itineraries
                ) else { return nil }
                return (footage, context)
            }
        }
        let ranked = SearchService.rank(
            query: searchText,
            items: items,
            catalog: catalog,
            locale: localeID,
            glossary: preference.glossary
        )
        visibleResults = SearchService.ordered(ranked, sort: librarySort, ascending: sortAscending)
        libraryEpoch += 1
    }

    private func openDatabase(for item: WarehousePreference) throws -> WarehouseDatabase {
        if ejectingWarehouseIDs.contains(item.id) || manuallyEjected[item.id] != nil { throw WarehouseDBError.closed }
        if let existing = databases[item.id], !existing.isClosed {
            guard existing.hasMoved else { return existing }
            // Another folder is there now. With none, opening would make one.
            guard store.isOnline(item) else { throw WarehouseDBError.missing(item.path) }
        }
        let db = try WarehouseDatabase(rootURL: item.url, warehouseID: item.id)
        databases[item.id] = db
        return db
    }

    private func installPlaybackKeys() {
        removePlaybackKeys()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handlePlaybackKey(event)
        }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            if event.window?.identifier?.rawValue == AppModel.libraryWindowID {
                self?.libraryGridClickedLast = GridFocusCatcher.contains(event)
            }
            return event
        }
        fullscreenObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didExitFullScreenNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.playback.noteSystemExitedFullscreen()
            }
        }
        fullscreenEnterObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didEnterFullScreenNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.playback.noteSystemEnteredFullscreen()
            }
        }
    }

    private func removePlaybackKeys() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
        if let fullscreenObserver {
            NotificationCenter.default.removeObserver(fullscreenObserver)
            self.fullscreenObserver = nil
        }
        if let fullscreenEnterObserver {
            NotificationCenter.default.removeObserver(fullscreenEnterObserver)
            self.fullscreenEnterObserver = nil
        }
    }

    private func handlePlaybackKey(_ event: NSEvent) -> NSEvent? {
        if applyCapturedShortcut(event) { return nil }
        if handleFontSizeKey(event) { return nil }
        if Self.isSettingsKeyWindow { return event }
        if Self.isTrimKeyWindow { return event }
        if Self.isEditingText { return event }
        if handleLibrarySelectAllKey(event) { return nil }
        if handleSidebarItineraryDeleteKey(event) { return nil }
        if handleGridDeleteKey(event) { return nil }
        let shortcuts = preference.shortcuts
        if playback.isPlaying, playback.canPlay {
            if shortcuts.matches(event, .gridLeft) {
                playback.skip(by: -PreviewPlayback.skipSeconds)
                return nil
            }
            if shortcuts.matches(event, .gridRight) {
                playback.skip(by: PreviewPlayback.skipSeconds)
                return nil
            }
        }
        if handleLibraryArrowKey(event) {
            return nil
        }
        if playback.isFullscreen, duplicatePendingDelete == nil, let delta = shortcuts.fullscreenStepDelta(
            keyCode: event.keyCode,
            modifiers: event.modifierFlags
        ) {
            hintSwitchInputSourceIfNeeded(event)
            stepFullscreenMedia(delta)
            return nil
        }
        if ShortcutKeyPolicy.allowsStepMedia(window: Self.currentShortcutWindow, isFullscreen: playback.isFullscreen),
           duplicatePendingDelete == nil {
            if shortcuts.matches(event, .previousMedia) {
                hintSwitchInputSourceIfNeeded(event)
                stepLibraryMedia(-1)
                return nil
            }
            if shortcuts.matches(event, .nextMedia) {
                hintSwitchInputSourceIfNeeded(event)
                stepLibraryMedia(1)
                return nil
            }
        }
        if shortcuts.matches(event, .clearSelection) || shortcuts.matches(event, .duplicateCancelTrash) {
            if isPinningItineraryLocation {
                isPinningItineraryLocation = false
                return nil
            }
            if playback.isFullscreen {
                playback.exitFullscreen()
                return nil
            }
            if duplicatesKeyboardActive > 0 {
                if duplicatePendingDelete != nil {
                    cancelDuplicateTrash()
                    return nil
                }
                if shortcuts.matches(event, .duplicateCancelTrash) {
                    return event
                }
            }
            if pendingAIConfirmation {
                cancelAITagging()
                return nil
            }
            if shortcuts.matches(event, .clearSelection) {
                exitFullscreenOrClearSelection()
                return nil
            }
        }
        if pendingAIConfirmation, shortcuts.matches(event, .confirmAI) {
            if duplicatesKeyboardActive > 0, duplicatePendingDelete != nil,
               shortcuts.matches(event, .duplicateConfirmTrash) {
                confirmDuplicateTrash()
                return nil
            }
            confirmAITagging()
            return nil
        }
        if duplicatesKeyboardActive > 0 {
            if duplicatePendingDelete != nil {
                if shortcuts.matches(event, .duplicateConfirmTrash) {
                    confirmDuplicateTrash()
                    return nil
                }
                return event
            }
            if shortcuts.matches(event, .duplicateKeepLeft) {
                hintSwitchInputSourceIfNeeded(event)
                proposeDuplicateKeepLeft()
                return nil
            }
            if shortcuts.matches(event, .duplicateKeepRight) {
                hintSwitchInputSourceIfNeeded(event)
                proposeDuplicateKeepRight()
                return nil
            }
            if shortcuts.matches(event, .duplicateKeepAll) {
                hintSwitchInputSourceIfNeeded(event)
                keepAllCurrentDuplicate()
                return nil
            }
            if shortcuts.matches(event, .fullscreen) {
                hintSwitchInputSourceIfNeeded(event)
                toggleSelectedFullscreen()
                return nil
            }
            if shortcuts.matches(event, .playPause) {
                hintSwitchInputSourceIfNeeded(event)
                if playback.media == nil { presentFocusedMedia() }
                guard playback.canPlay else { return event }
                playback.togglePlayPause()
                return nil
            }
            if shortcuts.matches(event, .fitZoom) {
                hintSwitchInputSourceIfNeeded(event)
                playback.resetZoom()
                return nil
            }
            if ShortcutKeys.looksLikeIMECharacter(event.characters) {
                hintSwitchInputSourceIfNeeded(event)
                return nil
            }
            return event
        }
        if shortcuts.matches(event, .playPause) {
            hintSwitchInputSourceIfNeeded(event)
            guard playback.canPlay else { return event }
            playback.togglePlayPause()
            return nil
        }
        if shortcuts.matches(event, .fullscreen) {
            hintSwitchInputSourceIfNeeded(event)
            toggleSelectedFullscreen()
            return nil
        }
        if shortcuts.matches(event, .fitZoom) {
            hintSwitchInputSourceIfNeeded(event)
            playback.resetZoom()
            return nil
        }
        if ShortcutKeys.looksLikeIMECharacter(event.characters) {
            hintSwitchInputSourceIfNeeded(event)
        }
        return event
    }

    /// 側欄選著行程時按 ⌫ 或 ⌘⌫：先問再刪。不放在選單快捷鍵，免得搜尋欄裡的 ⌘⌫ 被搶走。
    private func handleSidebarItineraryDeleteKey(_ event: NSEvent) -> Bool {
        var itinerarySelected = false
        if case .itinerary = sidebarSelection { itinerarySelected = true }
        guard ShortcutKeyPolicy.allowsSidebarItineraryDelete(
            window: Self.currentShortcutWindow,
            keyCode: event.keyCode,
            modifiers: event.modifierFlags,
            sidebarFocused: Self.isFocusInSidebar(),
            isEditingText: Self.isEditingText,
            itinerarySelected: itinerarySelected
        ) else { return false }
        guard pendingItineraryDelete == nil else { return true }
        requestDeleteSelectedItinerary()
        return true
    }

    /// 媒體格有焦點時按 ⌘⌫：刪選取裡找不到的紀錄（一筆直接刪，兩筆以上先問）。不碰檔案。
    private func handleGridDeleteKey(_ event: NSEvent) -> Bool {
        guard ShortcutKeyPolicy.allowsGridDelete(
            window: Self.currentShortcutWindow,
            keyCode: event.keyCode,
            modifiers: event.modifierFlags,
            sidebarFocused: Self.isFocusInSidebar(),
            gridHasFocus: libraryGridFocused && libraryGridClickedLast,
            isEditingText: Self.isEditingText,
            isFullscreen: playback.isFullscreen,
            duplicatesActive: duplicatesKeyboardActive > 0,
            hasMissingSelection: !selectedMissingFootage.isEmpty
        ) else { return false }
        guard pendingMissingDeleteIDs == nil else { return true }
        requestDeleteMissingInSelection()
        return true
    }

    private func handleLibraryArrowKey(_ event: NSEvent) -> Bool {
        guard ShortcutKeyPolicy.allowsGridMove(
            window: Self.currentShortcutWindow,
            isDualScreen: isDualScreen,
            sidebarFocused: Self.isFocusInSidebar(),
            libraryGridFocused: libraryGridFocused,
            isFullscreen: playback.isFullscreen,
            duplicatesActive: duplicatesKeyboardActive > 0,
            isDuplicatesCollection: sidebarSelection == .collection(.duplicates)
                || sidebarSelection == .collection(.retouch)
        ) else { return false }
        guard let direction = preference.shortcuts.libraryGridDirection(
            keyCode: event.keyCode,
            modifiers: event.modifierFlags
        ) else { return false }
        if ShortcutKeys.isUSLetter(event.keyCode) {
            hintSwitchInputSourceIfNeeded(event)
        }
        activateMediaListKeys()
        moveLibrarySelection(direction, extend: event.modifierFlags.contains(.shift))
        return true
    }

    static var currentShortcutWindow: ShortcutKeyWindow {
        if isTrimKeyWindow { return .trim }
        if isSettingsKeyWindow { return .settings }
        if isPlayerStageKeyWindow { return .playerStage }
        let id = NSApp.keyWindow?.identifier?.rawValue ?? ""
        if id == "duplicates" || id == "shortcuts" || id == "help" {
            return .sheet
        }
        return .library
    }

    static var isEditingText: Bool {
        guard let responder = NSApp.keyWindow?.firstResponder else { return false }
        if let field = responder as? NSTextField {
            return field.isEditable
        }
        if let textView = responder as? NSTextView {
            return textView.isEditable
        }
        return false
    }

    static let settingsWindowID = "settings"
    static let libraryWindowID = "library"
    static let playerStageWindowID = "playerStage"

    static var isSettingsKeyWindow: Bool {
        NSApp.keyWindow?.identifier?.rawValue == settingsWindowID
    }

    static var isTrimKeyWindow: Bool {
        guard let window = NSApp.keyWindow else { return false }
        if window.identifier?.rawValue == "trim" { return true }
        return window.title == String(localized: "trim.title")
    }

    static var isLibraryKeyWindow: Bool {
        guard let window = NSApp.keyWindow else { return false }
        if isTrimKeyWindow || isSettingsKeyWindow { return false }
        let id = window.identifier?.rawValue ?? ""
        if id == playerStageWindowID { return false }
        return id != "duplicates" && id != "shortcuts" && id != "help"
    }

    static var isPlayerStageKeyWindow: Bool {
        NSApp.keyWindow?.identifier?.rawValue == playerStageWindowID
    }

    static func isFocusInSidebar(_ window: NSWindow? = NSApp.keyWindow) -> Bool {
        var responder = window?.firstResponder
        while let current = responder {
            if current is NSTableView || current is NSOutlineView {
                return true
            }
            responder = current.nextResponder
        }
        return false
    }

    private func database(forFootage id: UUID) -> WarehouseDatabase? {
        guard let footage = warehouses.flatMap(\.footage).first(where: { $0.id == id }) else { return nil }
        return databases[footage.warehouseID]
    }

    private func applyToSelection(_ body: (WarehouseDatabase, [UUID]) throws -> Void) {
        let grouped = Dictionary(grouping: selectedFootage, by: \.warehouseID)
        do {
            for (warehouseID, items) in grouped {
                guard let db = databases[warehouseID] else { continue }
                try body(db, items.map(\.id))
            }
            reloadFootage()
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private func setReconciling(_ id: UUID, _ value: Bool) {
        if let index = warehouses.firstIndex(where: { $0.id == id }) {
            warehouses[index].isReconciling = value
        }
    }
}

enum AITaggingProgressCopy {
    static func providerTitle(_ provider: AIProvider) -> String {
        String(localized: String.LocalizationValue(provider.localizationKey))
    }

    static func succeeded(_ filename: String, provider: AIProvider?) -> String {
        if let provider {
            return String(
                format: String(localized: "ai.last.success"),
                locale: .current,
                filename,
                providerTitle(provider)
            )
        }
        return String(format: String(localized: "ai.last.successUnknown"), locale: .current, filename)
    }

    static func failed(_ filename: String, provider: AIProvider?) -> String {
        if let provider {
            return String(
                format: String(localized: "ai.last.failed"),
                locale: .current,
                filename,
                providerTitle(provider)
            )
        }
        return String(format: String(localized: "ai.last.failedUnknown"), locale: .current, filename)
    }

    static func skipped(_ filename: String) -> String {
        String(format: String(localized: "ai.last.skipped"), locale: .current, filename)
    }

    static func attributedLine(_ string: String) -> AttributedString {
        var text = AttributedString(string)
        for provider in AIProvider.taggingPriority {
            guard let url = provider.usageURL else { continue }
            let name = providerTitle(provider)
            var searchStart = text.startIndex
            while searchStart < text.endIndex, let range = text[searchStart...].range(of: name) {
                text[range].link = url
                text[range].underlineStyle = .single
                searchStart = range.upperBound
            }
        }
        return text
    }
}

enum AITaggingStop {
    static func offersStop(total: Int) -> Bool {
        total > 10
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }
}

